import Foundation

/// The facts a profile is built from. `read(...)` collects them from an installed model's folder
/// (small JSON files and one safetensors header, never the weights); before download, Discover
/// builds them from the source's metadata alone.
nonisolated struct ProfileInputs: Sendable {
    var id: String
    var name: String
    var sourceID: String = ""
    var tags: [String] = []
    var task: ModelTask?
    var architecture: ModelArchitecture = .unknown
    var variant: WeightsVariant
    var license: LicenseInfo?
    var source: ModelSourceKind?
    var folder: URL?
    /// `model_index.json`: `_class_name`.
    var pipelineClass: String?
    /// `model_index.json`: component name → present (false when the entry is `null`).
    var pipelineComponents: [String: Bool] = [:]
    /// `model_index.json`: Wan 2.2's expert switch point.
    var boundaryRatio: Double?
    /// The denoiser's input channels (Wan: 16 T2V, 36 I2V, 48 TI2V).
    var inChannels: Int?
    /// `config.json`: `model_type` (transformers models such as MusicGen).
    var configModelType: String?
    /// `quantization_config.quant_method` anywhere in the configs.
    var quantMethod: String?
    /// Tensors of the main weight file, for single files and LoRAs.
    var tensors: [SafetensorsHeader.Tensor] = []
    /// The folder a linked file came from ("vae", "loras", "diffusion_models"…).
    var folderHint: String?
    /// `config.json` of a standalone VAE: `latent_channels` and `scaling_factor`.
    var latentChannels: Int?
    var scalingFactor: Double?
    /// `config.json` of a standalone diffusers component: `_class_name` ("ControlNetModel",
    /// "AutoencoderKL") and, for ControlNets, `cross_attention_dim` (its family).
    var configClassName: String?
    var crossAttentionDim: Int?

    init(id: String, name: String, variant: WeightsVariant) {
        self.id = id
        self.name = name
        self.variant = variant
    }

    init(descriptor: ModelDescriptor, variant: WeightsVariant, id: String, architecture: ModelArchitecture) {
        self.init(id: id, name: descriptor.name, variant: variant)
        sourceID = descriptor.sourceID
        tags = descriptor.tags
        task = descriptor.task
        self.architecture = architecture
        license = descriptor.license
        source = descriptor.source
    }

    /// Adds what the installed files say. Reads only small files and one header.
    mutating func read(folder: URL) {
        self.folder = folder
        let fm = FileManager.default
        func json(_ path: String) -> [String: Any]? {
            guard let data = fm.contents(atPath: folder.appendingPathComponent(path).path) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        if let index = json("model_index.json") {
            pipelineClass = index["_class_name"] as? String
            boundaryRatio = (index["boundary_ratio"] as? NSNumber)?.doubleValue
            for (key, value) in index where !key.hasPrefix("_") {
                if value is NSNull { pipelineComponents[key] = false }
                else if value is [Any] { pipelineComponents[key] = true }
            }
            for component in ["transformer", "unet"] {
                if let config = json("\(component)/config.json") {
                    inChannels = inChannels ?? (config["in_channels"] as? NSNumber)?.intValue ?? (config["in_dim"] as? NSNumber)?.intValue
                    quantMethod = quantMethod ?? Self.quantMethod(config)
                }
            }
        }
        if let config = json("config.json") {
            configModelType = config["model_type"] as? String
            quantMethod = quantMethod ?? Self.quantMethod(config)
            inChannels = inChannels ?? (config["in_dim"] as? NSNumber)?.intValue ?? (config["in_channels"] as? NSNumber)?.intValue
            latentChannels = (config["latent_channels"] as? NSNumber)?.intValue
            scalingFactor = (config["scaling_factor"] as? NSNumber)?.doubleValue
            configClassName = config["_class_name"] as? String
            crossAttentionDim = (config["cross_attention_dim"] as? NSNumber)?.intValue
        }
        if pipelineClass == nil {
            let weights = variant.files.filter { WeightsLayoutResolver.isWeightFile($0.path) && $0.format == .safetensors }
            if weights.count == 1, let header = try? RemoteSafetensorsReader.readLocalHeader(at: folder.appendingPathComponent(weights[0].path)) {
                tensors = header.tensors
            }
        }
    }

    private static func quantMethod(_ config: [String: Any]) -> String? {
        (config["quantization_config"] as? [String: Any])?["quant_method"] as? String
    }
}

/// Builds `ModelProfile`s. Pure: every decision is made from `ProfileInputs`, so each rule is
/// tested with small fixtures instead of model downloads.
nonisolated enum ModelProfiler {
    static func profile(_ inputs: ProfileInputs) -> ModelProfile {
        let names = Names(inputs)
        let tensorNames = inputs.tensors.map(\.name)
        let (category, confidence) = category(inputs, names: names, tensorNames: tensorNames)
        var architecture = inputs.architecture
        if architecture == .unknown {
            architecture = ArchitectureDetector.fromPipelineClass(inputs.pipelineClass)
                ?? ArchitectureDetector.fromNames(repoID: inputs.sourceID + " " + inputs.name, tags: inputs.tags)
                ?? ArchitectureDetector.fromTensorNames(tensorNames)
                ?? (isWanTensors(tensorNames) ? .wan : .unknown)
        }
        let isPipeline = inputs.pipelineClass != nil || inputs.variant.id == "pipeline"
        let weightFiles = inputs.variant.files.filter { WeightsLayoutResolver.isWeightFile($0.path) }
        var profile = ModelProfile(
            id: inputs.id, name: inputs.name, category: category, categoryConfidence: confidence,
            architecture: architecture, familyVersion: nil, tasks: inputs.task.map { [$0] } ?? [],
            sizeLabel: sizeLabel(names), format: isPipeline ? nil : weightFiles.first?.format,
            isPipeline: isPipeline, quantization: quantization(inputs, names: names),
            experts: nil, baseArchitecture: nil, diskBytes: inputs.variant.diskBytes,
            license: inputs.license, source: inputs.source, path: inputs.folder)

        if category == .embedding {
            profile.baseArchitecture = AddOnFamilyDetector.embeddingBase(tensors: inputs.tensors)
                ?? (inputs.architecture != .unknown ? inputs.architecture : nil)
        } else if category == .lora || category == .controlNet {
            profile.baseArchitecture = (category == .controlNet ? AddOnFamilyDetector.controlNetBase(inputs) : nil)
                ?? LoRABaseDetector.base(tensors: inputs.tensors, names: names.all)
                ?? (inputs.architecture != .unknown ? inputs.architecture : nil)
            if category == .lora, let base = profile.baseArchitecture { profile.architecture = base }
        } else if category == .vae {
            profile.baseArchitecture = AddOnFamilyDetector.vaeBase(inputs, names: names.all)
        }
        if architecture == .ltxVideo, names.contains("ltx-2") || names.contains("ltx2") || names.contains("ltx25") {
            profile.architecture = .ltx2
            if names.contains("ltx25") || names.contains("ltx-2.5") || names.contains("ltx2.5") { profile.familyVersion = "2.5" }
        }
        if architecture == .wan || names.contains("wan2") { applyWan(&profile, inputs: inputs, names: names, tensors: inputs.tensors) }
        if architecture == .hunyuanVideo, inputs.pipelineClass?.contains("15") == true || names.contains("1.5") || names.contains("1_5") {
            profile.familyVersion = "1.5"
        }
        if profile.tasks.isEmpty, category.isBaseModel, let media = architecture.mediaKind {
            profile.tasks = [media == .image ? .textToImage : media == .video ? .textToVideo : .textToAudio]
        }
        return profile
    }

    // MARK: Category

    static func category(_ inputs: ProfileInputs, names: Names, tensorNames: [String]) -> (ModelCategory, DetectionConfidence) {
        if inputs.variant.isLoRA || LoRABaseDetector.isLoRA(tensorNames) { return (.lora, .certain) }
        if inputs.pipelineClass != nil || inputs.variant.id == "pipeline" {
            return names.contains("controlnet") && inputs.pipelineClass == nil ? (.controlNet, .likely) : (.checkpoint, .certain)
        }
        if let type = inputs.configModelType, type.hasPrefix("musicgen") { return (.checkpoint, .certain) }
        switch inputs.configClassName {
        case "ControlNetModel"?, "ControlNetXSAdapter"?, "SD3ControlNetModel"?, "FluxControlNetModel"?: return (.controlNet, .certain)
        case "AutoencoderKL"?: return (.vae, .certain)
        default: break
        }
        if !tensorNames.isEmpty, let fromTensors = categoryFromTensors(tensorNames) { return (fromTensors, .certain) }
        if let hint = inputs.folderHint.flatMap(categoryFromFolder) { return (hint, .likely) }
        if let fromName = categoryFromName(names) { return (fromName, .likely) }
        return (.checkpoint, tensorNames.isEmpty ? .guess : .likely)
    }

    static func categoryFromTensors(_ names: [String]) -> ModelCategory? {
        func any(_ marker: String) -> Bool { names.contains { $0.contains(marker) } }
        func all(_ test: (String) -> Bool) -> Bool { !names.isEmpty && names.allSatisfy(test) }
        if any("controlnet_cond_embedding") || any("input_hint_block") || any("control_model.") || any("controlnet_blocks")
            || any("controlnet_down_blocks") { return .controlNet }
        let denoiser = any("model.diffusion_model.") || any("down_blocks.") || any("double_blocks.") || any("joint_blocks.")
            || any("transformer_blocks.") || isWanTensors(names) || any("single_blocks.")
        let vae = any("first_stage_model.") || any("vae.")
            || all { $0.hasPrefix("encoder.") || $0.hasPrefix("decoder.") || $0.hasPrefix("quant_conv") || $0.hasPrefix("post_quant_conv") }
        let textEncoder = any("text_model.encoder.") || any("encoder.block.0.layer") || any("cond_stage_model.") || any("conditioner.embedders.")
            || any("text_encoders.") || (any("model.layers.") && any("embed_tokens"))
        if !denoiser {
            if names.contains(where: { $0.hasPrefix("decoder.") }) && names.contains(where: { $0.hasPrefix("encoder.") })
                && !any("encoder.block.") && !any("text_model.") { return .vae }
            if vae && !textEncoder { return .vae }
            if textEncoder { return .textEncoder }
            if any("emb_params") || any("string_to_param") || (names.count <= 4 && (any("clip_l") || any("clip_g"))) { return .embedding }
            if (any("conv_first.") && any("body.")) || any("RRDB_trunk") || (any("model.0.weight") && any("model.1.sub")) { return .upscaler }
            return nil
        }
        let hasVAE = any("first_stage_model.") || any("vae.")
        let hasText = textEncoder
        return hasVAE && hasText ? .checkpoint : .diffusionModel
    }

    static func categoryFromFolder(_ folder: String) -> ModelCategory? {
        switch folder.lowercased() {
        case "checkpoints", "stable-diffusion": return .checkpoint
        case "diffusion_models", "unet": return .diffusionModel
        case "loras", "lora", "lycoris": return .lora
        case "vae": return .vae
        case "text_encoders", "clip", "t5": return .textEncoder
        case "controlnet": return .controlNet
        case "upscale_models", "esrgan", "realesrgan": return .upscaler
        case "embeddings", "textual_inversion": return .embedding
        default: return nil
        }
    }

    static func categoryFromName(_ names: Names) -> ModelCategory? {
        let file = names.files
        if file.contains("controlnet") || file.contains("control_v11") { return .controlNet }
        if file.contains("esrgan") || file.contains("upscal") || file.range(of: #"\b[248]x[_-]"#, options: .regularExpression) != nil { return .upscaler }
        if file.contains("umt5") || file.contains("t5xxl") || file.contains("clip_l") || file.contains("clip_g") || file.contains("text_encoder")
            || file.contains("llava_llama") || file.contains("qwen_2.5_vl") { return .textEncoder }
        if file.contains("vae") && !file.contains("vae_included") { return .vae }
        if file.contains("embedding") || file.contains("textual_inversion") { return .embedding }
        return nil
    }

    // MARK: Quantization

    static func quantization(_ inputs: ProfileInputs, names: Names) -> QuantizationInfo {
        let files = names.files
        if let method = inputs.quantMethod?.lowercased() {
            switch method {
            case "bitsandbytes": return QuantizationInfo(kind: .bitsAndBytes4, label: "bitsandbytes 4-bit")
            case "gptq": return QuantizationInfo(kind: .gptq, label: "GPTQ")
            case "awq": return QuantizationInfo(kind: .awq, label: "AWQ")
            case "gguf": return QuantizationInfo(kind: .gguf, label: "GGUF")
            default: return QuantizationInfo(kind: .unknown, label: method)
            }
        }
        if inputs.variant.files.contains(where: { $0.format == .gguf }) {
            let label = files.range(of: #"(iq\d_[a-z]+|q\d(_k)?(_[sml0-9])?|bf16|f16|f32)(?=\.gguf)"#, options: .regularExpression)
                .map { String(files[$0]).uppercased() }
            return QuantizationInfo(kind: .gguf, label: label.map { "GGUF \($0)" } ?? "GGUF")
        }
        let tensorNames = inputs.tensors.map(\.name)
        func tensor(_ marker: String) -> Bool { tensorNames.contains { $0.contains(marker) } }
        if tensor(".absmax") || tensor("quant_state") || tensor("quant_map") { return QuantizationInfo(kind: .bitsAndBytes4, label: "bitsandbytes 4-bit") }
        if tensor(".qweight") || tensor(".qzeros") { return QuantizationInfo(kind: files.contains("awq") ? .awq : .gptq, label: files.contains("awq") ? "AWQ" : "GPTQ") }
        if tensor(".scales") && tensor(".biases") { return QuantizationInfo(kind: .mlx, label: "MLX quantized") }
        if tensor(".weight_scale_2") || files.contains("nvfp4") || files.contains("fp4") { return QuantizationInfo(kind: .nvfp4, label: "NVFP4") }
        let dtypes = Set(inputs.tensors.map { $0.dtype.uppercased() })
        if dtypes.contains(where: { $0.hasPrefix("F8") }) || files.contains("fp8") || files.contains("e4m3") || files.contains("e5m2") {
            let scaled = tensor(".scale_weight") || tensor(".weight_scale") || files.contains("scaled")
            return QuantizationInfo(kind: scaled ? .fp8Scaled : .fp8, label: scaled ? "fp8 (scaled)" : "fp8")
        }
        if files.contains("mlx") && (files.contains("4bit") || files.contains("8bit")) {
            return QuantizationInfo(kind: .mlx, label: files.contains("4bit") ? "MLX 4-bit" : "MLX 8-bit")
        }
        if files.contains("nf4") || files.contains("bnb") { return QuantizationInfo(kind: .bitsAndBytes4, label: "bitsandbytes 4-bit") }
        if dtypes.contains("I8") && !tensorNames.isEmpty && dtypes.count <= 2 { return QuantizationInfo(kind: .int8, label: "int8") }
        if files.contains("int8") || files.contains("q8_0") { return QuantizationInfo(kind: .int8, label: "int8") }
        // Full precision: report the dominant type when known.
        if let components = inputs.variant.components.first(where: { $0.role == .denoiser }) ?? inputs.variant.components.first {
            if components.isQuantized { return QuantizationInfo(kind: .unknown, label: components.precisionLabel) }
            return QuantizationInfo(kind: .full, label: components.precisionLabel)
        }
        if let dominant = Dictionary(grouping: inputs.tensors, by: \.dtype).max(by: { $0.value.count < $1.value.count })?.key {
            return QuantizationInfo(kind: .full, label: ComponentWeights.label(forDType: dominant))
        }
        if files.contains("fp16") { return QuantizationInfo(kind: .full, label: "fp16") }
        if files.contains("bf16") { return QuantizationInfo(kind: .full, label: "bf16") }
        return QuantizationInfo(kind: .full, label: "16/32-bit")
    }

    // MARK: Wan

    static func isWanTensors(_ names: [String]) -> Bool {
        names.contains { $0.hasSuffix("patch_embedding.weight") } && names.contains { $0.contains("cross_attn.") }
    }

    /// Wan 2.1 / 2.2: version, task (T2V, I2V, TI2V), size and experts.
    static func applyWan(_ profile: inout ModelProfile, inputs: ProfileInputs, names: Names, tensors: [SafetensorsHeader.Tensor]) {
        profile.architecture = .wan
        let hasSecondExpert = inputs.pipelineComponents["transformer_2"] == true
        let channels = inputs.inChannels
            ?? tensors.first { $0.name.hasSuffix("patch_embedding.weight") }.flatMap { $0.shape.count > 1 ? Int($0.shape[1]) : nil }
        let role: ExpertInfo.ExpertRole? = names.contains("high_noise") || names.contains("high-noise") || names.contains("highnoise") ? .highNoise
            : names.contains("low_noise") || names.contains("low-noise") || names.contains("lownoise") ? .lowNoise : nil

        if hasSecondExpert || inputs.boundaryRatio != nil || role != nil || channels == 48
            || names.contains("wan2.2") || names.contains("wan2_2") || names.contains("wan2-2") || names.contains("wan22") {
            profile.familyVersion = "2.2"
        } else if names.contains("wan2.1") || names.contains("wan2_1") || names.contains("wan2-1") || names.contains("wan21") {
            profile.familyVersion = "2.1"
        }

        var tasks: [ModelTask] = []
        if channels == 48 || names.contains("ti2v") { tasks = [.textToVideo, .imageToVideo] }
        else if channels == 36 || inputs.pipelineClass == "WanImageToVideoPipeline" || names.contains("i2v") { tasks = [.imageToVideo] }
        else if channels == 16 || names.contains("t2v") || inputs.pipelineClass == "WanPipeline" { tasks = [.textToVideo] }
        if !tasks.isEmpty { profile.tasks = tasks }
        if channels == 48 || names.contains("ti2v") { profile.sizeLabel = profile.sizeLabel ?? "5B" }
        if hasSecondExpert || role != nil, profile.familyVersion == "2.2" { profile.sizeLabel = "A14B" }

        if hasSecondExpert { profile.experts = ExpertInfo(layout: .bothInPipeline) }
        else if let role, profile.category.isBaseModel { profile.experts = ExpertInfo(layout: .single(role)) }
        if profile.familyVersion == "2.2", profile.category.isBaseModel {
            profile.notes.append("Wan 2.2 hasn\u{2019}t been run in ModelForge on this Mac yet.")
        }
    }

    static func sizeLabel(_ names: Names) -> String? {
        let text = names.all
        guard let range = text.range(of: #"(?<![a-z0-9])(a14b|14b|5b|1\.3b|1_3b|2b|13b|8b|12b|2\.5b)(?![a-z0-9])"#, options: .regularExpression) else { return nil }
        return String(text[range]).uppercased().replacingOccurrences(of: "_", with: ".")
    }

    // MARK: Names

    /// Lowercased names to match against: the model's name, repo id, tags and file names.
    struct Names: Sendable {
        let all: String
        let files: String

        init(_ inputs: ProfileInputs) {
            files = inputs.variant.files.map { $0.path.lowercased() }.joined(separator: " ") + " " + inputs.variant.label.lowercased()
            all = ([inputs.name, inputs.sourceID] + inputs.tags).joined(separator: " ").lowercased() + " " + files
        }

        func contains(_ text: String) -> Bool { all.contains(text) }
    }
}

/// Which model family a LoRA (or another add-on) is made for, from its tensor names and shapes.
/// The family a standalone VAE or embedding was made for (Phase 5).
nonisolated enum AddOnFamilyDetector {
    /// SD 1.x/2.x and SDXL VAEs share one architecture; channels, the scaling factor and the
    /// name tell them apart. 16-channel VAEs are FLUX's or SD 3's.
    static func vaeBase(_ inputs: ProfileInputs, names: String) -> ModelArchitecture? {
        let lower = names.lowercased()
        let channels = inputs.latentChannels ?? inputs.tensors.first { $0.name.hasSuffix("decoder.conv_in.weight") }
            .flatMap { $0.shape.count > 1 ? Int($0.shape[1]) : nil }
        switch channels {
        case 16?:
            return lower.contains("sd3") || lower.contains("stable-diffusion-3") ? .sd3 : .flux1
        case 4?, nil:
            if let scaling = inputs.scalingFactor { return abs(scaling - 0.13025) < 0.0005 ? .sdxl : .sd15 }
            if lower.contains("sdxl") || lower.contains("xl") { return .sdxl }
            if lower.contains("sd15") || lower.contains("sd-vae") || lower.contains("1.5") || lower.contains("v1-5") || lower.contains("ft-mse")
                || lower.contains("ft-ema") { return .sd15 }
            return channels == 4 ? .sd15 : nil
        default:
            return nil
        }
    }

    /// A diffusers ControlNet's family, from its config.
    static func controlNetBase(_ inputs: ProfileInputs) -> ModelArchitecture? {
        switch inputs.configClassName {
        case "SD3ControlNetModel"?: return .sd3
        case "FluxControlNetModel"?: return .flux1
        default: break
        }
        switch inputs.crossAttentionDim {
        case 768?: return .sd15
        case 1024?: return .sd2
        case 2048?: return .sdxl
        default: return nil
        }
    }

    /// Textual inversion: SDXL files hold `clip_l` and `clip_g`; SD 1.x vectors are 768 wide,
    /// SD 2.x vectors 1024.
    static func embeddingBase(tensors: [SafetensorsHeader.Tensor]) -> ModelArchitecture? {
        if tensors.contains(where: { $0.name == "clip_g" }) { return .sdxl }
        guard let vector = tensors.first(where: { $0.name == "emb_params" || $0.name.hasPrefix("string_to_param") }) ?? tensors.first,
              let width = vector.shape.last else { return nil }
        switch width {
        case 768: return .sd15
        case 1024: return .sd2
        case 1280: return .sdxl
        default: return nil
        }
    }
}

nonisolated enum LoRABaseDetector {
    static func isLoRA(_ names: [String]) -> Bool {
        names.contains { $0.contains("lora_down") || $0.contains("lora_up") || $0.contains("lora_A") || $0.contains("lora_B") || $0.contains(".lora.") }
    }

    static func base(tensors: [SafetensorsHeader.Tensor], names: String = "") -> ModelArchitecture? {
        let keys = tensors.map(\.name)
        func any(_ marker: String) -> Bool { keys.contains { $0.contains(marker) } }
        if !keys.isEmpty {
            // Video transformers first: their keys overlap with FLUX's and SD3's.
            if any("img_attn_qkv") || any("individual_token_refiner") || any("txt_in.") && any("double_blocks") && !any("img_attn.qkv") && any("token_refiner") {
                return .hunyuanVideo
            }
            if any("cross_attn.") && (any("self_attn.") || any("ffn.")) && any("blocks.") { return .wan }
            if any("double_blocks") || any("single_blocks") || any("single_transformer_blocks") { return .flux1 }
            if any("joint_blocks") || any("context_block") { return .sd3 }
            // SD-family UNets: cross-attention width identifies the version.
            if let dim = crossAttentionDim(tensors) {
                switch dim {
                case 768: return .sd15
                case 1024: return .sd2
                case 2048: return .sdxl
                default: break
                }
            }
            if any("lora_te2") || any("text_encoder_2") || any("lora_unet_input_blocks_4") && any("lora_unet_label_emb") { return .sdxl }
            if any("lora_unet_") || any("unet.down_blocks") { return .sd15 }
            if any("transformer_blocks.") && any("attn1.") && !any("down_blocks") {
                // Video DiTs (LTX, CogVideoX) share key names; the file's names decide.
                let lower = names.lowercased()
                if lower.contains("ltx") { return lower.contains("ltx-2") || lower.contains("ltx2") ? .ltx2 : .ltxVideo }
                if lower.contains("cogvideo") { return .cogVideoX }
            }
        }
        return ArchitectureDetector.fromNames(repoID: names, tags: [])
    }

    /// The input width of a cross-attention key projection's LoRA-down matrix.
    static func crossAttentionDim(_ tensors: [SafetensorsHeader.Tensor]) -> UInt64? {
        let candidates = tensors.filter {
            ($0.name.contains("attn2") && ($0.name.contains("to_k") || $0.name.contains("to_v")))
                && ($0.name.contains("lora_down") || $0.name.contains("lora_A") || $0.name.contains("lora.down"))
        }
        return candidates.compactMap { $0.shape.count == 2 ? $0.shape[1] : nil }.max()
    }
}

/// Pairs Wan 2.2 single-file experts across the Library: a high-noise file with the low-noise file
/// of the same task and size.
nonisolated enum ExpertPairing {
    static func pair(_ profiles: [ModelProfile]) -> [ModelProfile] {
        var result = profiles
        for index in result.indices {
            guard case .single(let role)? = result[index].experts?.layout else { continue }
            let me = result[index]
            let partner = result.first { other in
                guard other.id != me.id, case .single(let otherRole)? = other.experts?.layout, otherRole == role.other else { return false }
                return other.architecture == me.architecture && other.familyVersion == me.familyVersion
                    && Set(other.tasks) == Set(me.tasks) && (other.sizeLabel == me.sizeLabel || other.sizeLabel == nil || me.sizeLabel == nil)
            }
            result[index].experts?.pairedWith = partner?.id
        }
        return result
    }
}
