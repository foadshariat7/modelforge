import Foundation

/// A parsed safetensors header.
///
/// File layout: 8-byte little-endian header length N, then N bytes of JSON:
/// `{"tensor.name": {"dtype": "BF16", "shape": [3072, 3072], "data_offsets": [start, end]}, …,
///   "__metadata__": {…}}`. Tensor data follows. Reading only the first 8 + N
/// bytes tells us every tensor's shape and dtype, which is how ModelForge counts
/// parameters without downloading multi-gigabyte files.
nonisolated struct SafetensorsHeader: Equatable, Sendable {
    struct Tensor: Equatable, Sendable {
        var name: String
        var dtype: String
        var shape: [UInt64]
        /// From `data_offsets`; exact on-disk size of this tensor.
        var byteCount: UInt64

        var elementCount: UInt64 { shape.reduce(1, *) }
    }

    var tensors: [Tensor]
    var metadata: [String: String]

    /// Headers larger than this are rejected as corrupt (real ones are < 10 MB).
    static let maximumHeaderLength: UInt64 = 100 * 1024 * 1024

    enum ParseError: Error, Equatable {
        case tooShort
        case headerTooLarge(UInt64)
        case invalidJSON
        case invalidTensorEntry(String)
    }

    /// Reads the 8-byte length prefix.
    static func headerLength(from prefix: Data) throws -> UInt64 {
        guard prefix.count >= 8 else { throw ParseError.tooShort }
        var length: UInt64 = 0
        for (index, byte) in prefix.prefix(8).enumerated() {
            length |= UInt64(byte) << (8 * UInt64(index))
        }
        guard length > 1, length <= maximumHeaderLength else { throw ParseError.headerTooLarge(length) }
        return length
    }

    /// Parses from the start of a file (length prefix + JSON). Extra bytes are ignored.
    init(fileData data: Data) throws {
        let length = try Self.headerLength(from: data)
        guard UInt64(data.count) >= 8 + length else { throw ParseError.tooShort }
        let start = data.startIndex + 8
        try self.init(json: data.subdata(in: start..<(start + Int(length))))
    }

    /// Parses the JSON part only.
    init(json: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw ParseError.invalidJSON
        }
        var tensors: [Tensor] = []
        tensors.reserveCapacity(object.count)
        var metadata: [String: String] = [:]

        for (name, value) in object {
            if name == "__metadata__" {
                if let dict = value as? [String: Any] {
                    for (key, item) in dict { metadata[key] = item as? String ?? "\(item)" }
                }
                continue
            }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let shapeValues = entry["shape"] as? [NSNumber],
                  let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2
            else { throw ParseError.invalidTensorEntry(name) }
            let begin = offsets[0].uint64Value
            let end = offsets[1].uint64Value
            guard end >= begin else { throw ParseError.invalidTensorEntry(name) }
            tensors.append(Tensor(name: name, dtype: dtype,
                                  shape: shapeValues.map(\.uint64Value),
                                  byteCount: end - begin))
        }
        self.tensors = tensors.sorted { $0.name < $1.name }
        self.metadata = metadata
    }

    init(tensors: [Tensor], metadata: [String: String] = [:]) {
        self.tensors = tensors
        self.metadata = metadata
    }
}

// MARK: - Summaries

/// Turns raw tensor lists into `ComponentWeights`.
nonisolated enum SafetensorsSummarizer {
    /// Tensor-name markers of quantization metadata: MLX (`.scales`/`.biases`),
    /// bitsandbytes (`.absmax`, `quant_state`, `quant_map`, `.SCB`), and
    /// scaled fp8/fp4 checkpoints (`weight_scale`, `input_scale`, `scale_weight`).
    private static let quantizationMarkers = [
        ".scales", ".biases", ".absmax", "quant_state", "quant_map", ".SCB",
        ".weight_scale", ".weight_scale_2", ".input_scale", ".scale_weight", ".scale_input",
    ]

    /// Attention projection names across diffusers, original SD/FLUX checkpoints and transformers.
    private static let loraTargetMarkers = [
        "to_q.", "to_k.", "to_v.", "to_out.0.", "add_q_proj.", "add_k_proj.", "add_v_proj.", "to_add_out.",
        "q_proj.", "k_proj.", "v_proj.", "out_proj.", "o_proj.",
        "attn.qkv.", "attn.proj.", "attn1.", "attn2.", ".qkv.",
    ]

    /// Summarizes tensors as one component.
    static func component(
        name: String,
        role: ComponentRole,
        tensors: [SafetensorsHeader.Tensor],
        quantizedLabel: String? = nil
    ) -> ComponentWeights {
        var bytesByDType: [String: UInt64] = [:]
        var storedBytes: UInt64 = 0
        var parameters: UInt64 = 0
        var loraDims: UInt64 = 0
        var hasQuantizationMetadata = false
        var floatMetadataBytes: UInt64 = 0

        for tensor in tensors {
            bytesByDType[tensor.dtype, default: 0] += tensor.byteCount
            storedBytes += tensor.byteCount
            if quantizationMarkers.contains(where: tensor.name.hasSuffix) || tensor.name.contains("quant_state") {
                hasQuantizationMetadata = true
                if !["U32", "U8", "I8", "U16"].contains(tensor.dtype) { floatMetadataBytes += tensor.byteCount }
                continue // metadata, not parameters
            }
            parameters += tensor.elementCount
            if tensor.shape.count == 2, tensor.name.hasSuffix(".weight"),
               loraTargetMarkers.contains(where: tensor.name.contains) {
                loraDims += tensor.shape[0] + tensor.shape[1]
            }
        }

        // Only integer-packed weights stay quantized in memory. Scaled fp8
        // checkpoints also carry scale tensors but get upcast to 16-bit on Apple GPUs.
        let integerBytes = ["U32", "U8", "I8", "U16"].reduce(0) { $0 + (bytesByDType[$1] ?? 0) }
        let isQuantized = hasQuantizationMetadata && integerBytes > storedBytes / 4

        // Packed integer weights (MLX stores 8 × 4-bit values per U32; fp4 packs
        // 2 per byte) undercount logical parameters; estimate from stored bits instead.
        if isQuantized {
            let floatBytes = storedBytes - integerBytes - min(floatMetadataBytes, storedBytes - integerBytes)
            // Assume 4-bit packing for MLX U32 (most common); 8-bit stays 1 byte each.
            let packedParams = (bytesByDType["U32"] ?? 0) * 2 + (bytesByDType["U8"] ?? 0) * 2
                + (bytesByDType["I8"] ?? 0) + (bytesByDType["U16"] ?? 0)
            parameters = max(parameters, packedParams + floatBytes / 2)
        }

        let label = quantizedLabel ?? (isQuantized ? "quantized" : nil)
        return ComponentWeights(
            name: name, role: role, parameterCount: parameters, storedBytes: storedBytes,
            bytesByDType: bytesByDType, isQuantized: isQuantized, quantizedLabel: label,
            loraTargetDimensionSum: loraDims, confidence: .exact
        )
    }

    /// True when most tensors are LoRA factors (diffusers/PEFT `lora_A/lora_B`,
    /// kohya `lora_up/lora_down`, plus their `alpha` scalars).
    static func isLoRA(_ tensors: [SafetensorsHeader.Tensor]) -> Bool {
        guard !tensors.isEmpty else { return false }
        let markers = ["lora_A", "lora_B", "lora_up", "lora_down", "lora.up", "lora.down", ".alpha", "lora_te", "lora_unet"]
        let count = tensors.filter { tensor in markers.contains { tensor.name.contains($0) } }.count
        return count * 2 > tensors.count
    }

    /// The text-conditioning width a LoRA was trained against, from a
    /// cross-attention key projection: 768 = SD 1.x, 1024 = SD 2.x, 2048 = SDXL.
    static func loraCrossAttentionDim(_ tensors: [SafetensorsHeader.Tensor]) -> UInt64? {
        let candidate = tensors.first { tensor in
            (tensor.name.contains("attn2.to_k") || tensor.name.contains("attn2_to_k"))
                && (tensor.name.contains("lora_A") || tensor.name.contains("lora_down") || tensor.name.contains("lora.down"))
                && tensor.shape.count == 2
        }
        return candidate?.shape.last
    }

    /// Splits an all-in-one checkpoint (original SD/SDXL/ComfyUI layout) into
    /// its pipeline parts by tensor-name prefix. Unprefixed tensors (e.g. a bare
    /// FLUX transformer file) count as the main model.
    static func splitSingleFile(_ tensors: [SafetensorsHeader.Tensor]) -> [ComponentWeights] {
        var groups: [ComponentRole: [SafetensorsHeader.Tensor]] = [:]
        for tensor in tensors {
            groups[role(forSingleFileTensor: tensor.name), default: []].append(tensor)
        }
        let order: [ComponentRole] = [.denoiser, .textEncoder, .vae, .audioCodec, .other]
        return order.compactMap { role in
            guard let group = groups[role], !group.isEmpty else { return nil }
            let name: String
            switch role {
            case .denoiser: name = "model"
            case .textEncoder: name = "text_encoders"
            case .vae: name = "vae"
            case .audioCodec: name = "audio_codec"
            case .other: name = "other"
            }
            return component(name: name, role: role, tensors: group)
        }
    }

    static func role(forSingleFileTensor name: String) -> ComponentRole {
        if name.hasPrefix("cond_stage_model.") || name.hasPrefix("conditioner.") || name.hasPrefix("text_encoders.")
            || name.hasPrefix("text_encoder.") || name.hasPrefix("text_model.") || name.hasPrefix("encoder.block.") {
            return .textEncoder
        }
        if name.hasPrefix("first_stage_model.") || name.hasPrefix("vae.") {
            return .vae
        }
        return .denoiser
    }
}
