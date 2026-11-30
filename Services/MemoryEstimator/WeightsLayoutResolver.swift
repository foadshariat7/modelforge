import Foundation

/// A plan for one variant: which files make up which component.
/// Produced from a file listing alone, before any header is read.
nonisolated struct VariantPlan: Equatable, Sendable {
    struct Component: Equatable, Sendable {
        var name: String
        var role: ComponentRole
        /// One file, or all shards of a sharded file.
        var files: [ModelFile]
        /// True for an all-in-one checkpoint that should be split by tensor prefix.
        var isSingleFileCheckpoint: Bool
    }

    var id: String
    var label: String
    var components: [Component]

    var files: [ModelFile] { components.flatMap(\.files) }
}

/// Works out which weight files in a repository make up a runnable model.
///
/// Handles the layouts that matter in practice:
/// 1. **Diffusers pipelines** (`model_index.json` + one folder per component),
///    picking one precision variant per folder (prefers `fp16`) and grouping shards.
/// 2. **Component folders without `model_index.json`** (e.g. mflux / MLX exports).
/// 3. **Standalone files** (single-file checkpoints, GGUF quantization sets):
///    each file or shard group becomes a separate variant the user can pick.
nonisolated enum WeightsLayoutResolver {
    static let weightExtensions = [".safetensors", ".gguf", ".ckpt", ".bin", ".pt", ".pth"]

    /// Folders that never hold weights needed for generation.
    static let ignoredFolders: Set<String> = [
        "scheduler", "guider", "tokenizer", "tokenizer_2", "tokenizer_3", "feature_extractor", "safety_checker",
        "loras", "lora", "controlnet", "embeddings", "upscale_models", "samples", "assets", "images",
        "onnx", "openvino", "flax", "tf", "coreml",
        // Optional pipeline parts ModelForge doesn't use (LTX-2's prompt enhancer alone is 10 GB).
        "prompt_enhancer", "processor", "duration_head",
    ]

    /// Folder names (in stand-alone layouts) that hold auxiliary parts rather than alternative models.
    static let auxiliaryFolders: Set<String> = ["text_encoders", "text_encoder", "clip", "clip_vision", "vae", "vae_approx"]

    static let componentFolderPattern = #"^(unet|transformer(_\d)?|prior|decoder|text_encoder(_\d)?|vae|audio_vae|vocoder|image_encoder|projection_model|language_model|audio_encoder|connectors)$"#

    /// - Parameter pipelineComponents: folder names listed in `model_index.json`
    ///   (when it was readable). Folders not listed are extras such as
    ///   `vae_decoder` exports and are ignored.
    static func resolve(files: [ModelFile], hasModelIndex: Bool, pipelineComponents: Set<String>? = nil) -> [VariantPlan] {
        let weights = files.filter { isWeightFile($0.path) && !isIgnored($0.path) }
        guard !weights.isEmpty else { return [] }

        let componentFolders = Dictionary(grouping: weights.filter { $0.path.contains("/") }) {
            String($0.path.split(separator: "/").first!)
        }
        let recognizedFolders = componentFolders.filter { folder, _ in
            if let pipelineComponents { return pipelineComponents.contains(folder) }
            return folder.range(of: componentFolderPattern, options: .regularExpression) != nil
        }

        if hasModelIndex || (!recognizedFolders.isEmpty && recognizedFolders.keys.contains(where: isDenoiserFolder)) {
            let components = recognizedFolders.keys.sorted(by: componentOrder).compactMap { folder -> VariantPlan.Component? in
                guard let files = pickVariant(in: recognizedFolders[folder]!) else { return nil }
                return .init(name: folder, role: role(forFolder: folder), files: files, isSingleFileCheckpoint: false)
            }
            if !components.isEmpty {
                let precisions = Set(components.compactMap { variantName(of: $0.files[0].fileName) })
                let suffix = precisions.isEmpty ? "" : " (\(precisions.sorted().joined(separator: ", ")))"
                return [VariantPlan(id: "pipeline", label: "Full pipeline\(suffix)", components: components)]
            }
        }

        // Stand-alone files: each shard group is an alternative variant.
        let standalone = weights.filter { file in
            let parts = file.path.split(separator: "/").dropLast().map { String($0).lowercased() }
            return !parts.contains(where: auxiliaryFolders.contains)
        }
        let groups = Dictionary(grouping: standalone) { shardGroupKey(for: $0.path) }
        var plans = groups.map { key, group -> VariantPlan in
            let sorted = group.sorted { $0.path < $1.path }
            let label = displayLabel(forGroupKey: key, files: sorted)
            return VariantPlan(id: key, label: label, components: [
                .init(name: "model", role: .denoiser, files: sorted, isSingleFileCheckpoint: true),
            ])
        }
        // Prefer safetensors over pickle when both exist for the same model.
        if plans.contains(where: { $0.files.first?.format == .safetensors || $0.files.first?.format == .gguf }) {
            plans.removeAll { $0.files.first?.format == .pickle }
        }
        return plans.sorted { $0.files.reduce(0) { $0 + $1.sizeBytes } < $1.files.reduce(0) { $0 + $1.sizeBytes } }
    }

    // MARK: Helpers

    static func isWeightFile(_ path: String) -> Bool {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        // Exports for other runtimes that happen to use weight-like extensions.
        if name.hasPrefix("openvino_") || name.hasPrefix("flax_") || name.hasSuffix(".onnx_data") { return false }
        if lower.hasSuffix("training_args.bin") || lower.hasSuffix("optimizer.pt") || lower.hasSuffix("scheduler.pt") { return false }
        return weightExtensions.contains(where: lower.hasSuffix)
    }

    static func isIgnored(_ path: String) -> Bool {
        let folders = path.split(separator: "/").dropLast().map { String($0).lowercased() }
        return folders.contains(where: ignoredFolders.contains)
    }

    static func isDenoiserFolder(_ folder: String) -> Bool {
        role(forFolder: folder) == .denoiser
    }

    static func role(forFolder folder: String) -> ComponentRole {
        let name = folder.lowercased()
        if name == "unet" || name.hasPrefix("transformer") || name == "prior" || name == "decoder" || name == "language_model" { return .denoiser }
        if name.hasPrefix("text_encoder") || name == "projection_model" { return .textEncoder }
        if name.hasPrefix("vae") || name == "audio_vae" { return .vae }
        if name == "vocoder" || name == "audio_encoder" { return .audioCodec }
        return .other
    }

    /// Denoiser first, then encoders, then VAE: the order a pipeline loads in.
    private static func componentOrder(_ a: String, _ b: String) -> Bool {
        let rank: (String) -> Int = {
            switch role(forFolder: $0) {
            case .denoiser: return 0
            case .textEncoder: return 1
            case .vae: return 2
            case .audioCodec: return 3
            case .other: return 4
            }
        }
        return (rank(a), a) < (rank(b), b)
    }

    /// Within a component folder, picks one variant's files.
    /// Preference: safetensors over pickle; `fp16` variant, then no variant, then others;
    /// `non_ema`/`ema` training variants only if nothing else exists.
    static func pickVariant(in files: [ModelFile]) -> [ModelFile]? {
        let byFormat = Dictionary(grouping: files, by: \.format)
        let pool = byFormat[.safetensors] ?? byFormat[.gguf] ?? byFormat[.pickle] ?? files
        let byVariant = Dictionary(grouping: pool) { variantName(of: $0.fileName) ?? "" }
        let preference: [String] = ["fp16", "", "bf16"]
        for name in preference {
            if let match = byVariant[name] { return match.sorted { $0.path < $1.path } }
        }
        let fallback = byVariant.filter { !$0.key.contains("ema") }.min { $0.value.count < $1.value.count }
            ?? byVariant.first
        return fallback?.value.sorted { $0.path < $1.path }
    }

    /// "diffusion_pytorch_model.fp16.safetensors" → "fp16";
    /// "model.fp16-00001-of-00002.safetensors" → "fp16"; "model.safetensors" → nil.
    static func variantName(of fileName: String) -> String? {
        var stem = fileName
        if let dot = stem.lastIndex(of: ".") { stem = String(stem[..<dot]) }
        stem = stem.replacingOccurrences(of: #"-\d{5}-of-\d{5}$"#, with: "", options: .regularExpression)
        let parts = stem.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let candidate = String(parts.last!)
        let known = ["fp16", "bf16", "fp32", "non_ema", "ema", "fp8"]
        return known.contains(candidate.lowercased()) ? candidate.lowercased() : nil
    }

    /// Groups "model-00001-of-00003.safetensors" … into one key.
    static func shardGroupKey(for path: String) -> String {
        path.replacingOccurrences(of: #"-\d{5}-of-\d{5}(\.[a-z]+)$"#, with: "$1", options: .regularExpression)
    }

    static func displayLabel(forGroupKey key: String, files: [ModelFile]) -> String {
        let name = (key as NSString).lastPathComponent
        if let quant = ggufQuantization(in: name) { return quant }
        return files.count > 1 ? "\(name) (\(files.count) parts)" : name
    }

    /// "flux1-dev-Q4_K_M.gguf" → "Q4_K_M".
    static func ggufQuantization(in fileName: String) -> String? {
        guard fileName.lowercased().hasSuffix(".gguf") else { return nil }
        let pattern = #"(?i)(IQ\d_[A-Z]+|Q\d_K_[SML]|Q\d_K|Q\d_\d|Q\d|BF16|F16|F32)"#
        guard let range = fileName.range(of: pattern, options: .regularExpression) else { return nil }
        return String(fileName[range]).uppercased()
    }

    /// Approximate bits per weight for GGUF quant labels (used for parameter estimates).
    static func ggufBitsPerWeight(_ label: String?) -> Double {
        guard let label = label?.uppercased() else { return 4.5 }
        if label == "F32" { return 32 }
        if label == "F16" || label == "BF16" { return 16 }
        if label.hasPrefix("Q8") { return 8.5 }
        if label.hasPrefix("Q6") { return 6.56 }
        if label.hasPrefix("Q5") { return 5.5 }
        if label.hasPrefix("Q4") || label.hasPrefix("IQ4") { return 4.5 }
        if label.hasPrefix("Q3") || label.hasPrefix("IQ3") { return 3.5 }
        if label.hasPrefix("Q2") || label.hasPrefix("IQ2") { return 2.6 }
        return 4.5
    }
}
