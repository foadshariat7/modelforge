import Foundation

/// The compatibility rules that depend on what a model *is* (spec §8.3): its category, its
/// quantization and, for Wan 2.2, its experts. Checked before the engine's own layout rules, by
/// Discover (before download), the Library, the workspaces and workflow validation, so the same
/// file gets the same answer everywhere, before anything runs.
///
/// Engine-specific layout rules stay with each engine (`PyTorchBackend.support(for:)`), so adding
/// an engine means adding its entry here and its own rules there.
nonisolated enum ModelCompatibility {
    /// A reason the model can't run on `engine`, or nil to let the engine's own rules decide.
    static func preCheck(_ profile: ModelProfile, engine: InferenceBackendKind = .pytorchMPS) -> String? {
        identityCheck(profile) ?? quantizationCheck(profile, engine: engine)
    }

    /// What the file is: an add-on that nothing uses yet, or one half of a Wan 2.2 expert pair.
    /// Checked before the engine's layout rules (it's the more precise explanation).
    static func identityCheck(_ profile: ModelProfile) -> String? {
        if profile.category.isNotUsedYet {
            return "\(profile.name) is \(profile.category.phrase). Nothing in ModelForge uses \(profile.category.pluralPhrase) yet; it stays in your Library for when that arrives."
        }
        if profile.category == .vae {
            return "\(profile.name) is a VAE, used together with a model: choose it under VAE in the Image screen, or with a Load VAE node."
        }
        if profile.category == .embedding {
            return "\(profile.name) is an embedding, used together with a model: add it in the Image screen, or with a Load Embedding node."
        }
        if profile.category == .controlNet {
            return "\(profile.name) is a ControlNet, used together with a model: choose it under Guide image in the Image screen, or with an Apply ControlNet node."
        }
        guard profile.category != .lora else { return nil }

        if case .single(let role)? = profile.experts?.layout {
            let pair = profile.experts?.pairedWith == nil
                ? " Its \(role.other.title) partner isn\u{2019}t installed either."
                : ""
            return "This is the \(profile.familyTitle) \(role.title) expert as a single file (ComfyUI\u{2019}s layout).\(pair) ModelForge runs Wan 2.2 as a diffusers pipeline, which holds both experts with their text encoder and VAE. Download that version in Discover."
        }
        return nil
    }

    /// Weight formats the engine can't load. Checked after the engine's layout rules, which name
    /// the exact version to get instead when they know it.
    static func quantizationCheck(_ profile: ModelProfile, engine: InferenceBackendKind = .pytorchMPS) -> String? {
        guard profile.category != .lora else { return nil }
        switch engine {
        case .pytorchMPS:
            switch profile.quantization.kind {
            case .bitsAndBytes4:
                return "\(profile.name) uses bitsandbytes 4-bit weights, which need an NVIDIA GPU. Choose a 16-bit version."
            case .gptq, .awq:
                return "\(profile.name) uses \(profile.quantization.label) weights, which need an NVIDIA GPU. Choose a 16-bit version."
            case .nvfp4:
                return "\(profile.name) uses NVFP4 weights, made for NVIDIA Blackwell GPUs. Choose a 16-bit version."
            case .mlx:
                return "\(profile.name) is quantized for MLX, which ModelForge\u{2019}s engine doesn\u{2019}t use yet. Choose the PyTorch (diffusers) version."
            case .fp8, .fp8Scaled:
                return "\(profile.name) stores its weights as \(profile.quantization.label), a format for NVIDIA GPUs and ComfyUI. ModelForge runs 16-bit weights on Apple silicon; choose a 16-bit (fp16/bf16) version."
            case .full, .int8, .gguf, .unknown:
                return nil
            }
        case .mlx:
            return "The MLX engine isn\u{2019}t available yet."
        case .coreML:
            return "Core ML models aren\u{2019}t supported yet."
        case .cloud:
            return nil
        }
    }

    /// Whether a standalone VAE can decode for `model`'s family (Phase 5). VAEs are shared within
    /// a family group (SD 1.x and 2.x use the same one). An unknown family is allowed: the engine
    /// reports a real mismatch.
    static func vaeCheck(vae: ModelProfile, model: ModelArchitecture) -> String? {
        vaeCheck(name: vae.name, base: vae.baseArchitecture, model: model)
    }

    static func vaeCheck(name: String, base: ModelArchitecture?, model: ModelArchitecture) -> String? {
        let family = ImageFamilies.adapter(for: model)
        guard family.supportsVAESwap else {
            return "\(model.title) models keep their own VAE in ModelForge so far."
        }
        guard let base, base != .unknown else { return nil }
        if ImageFamilies.adapter(for: base).vaeGroup != family.vaeGroup {
            return "\(name) is a VAE for \(base.title), but the model is \(model.title)."
        }
        return nil
    }

    /// Whether latents of one family can be decoded by a VAE of another (same VAE group).
    static func latentFits(latent: ModelArchitecture, vae: ModelArchitecture) -> Bool {
        latent == .unknown || vae == .unknown || ImageFamilies.adapter(for: latent).vaeGroup == ImageFamilies.adapter(for: vae).vaeGroup
    }

    /// Whether an embedding fits `model`'s text encoder (SD 1.x and 2.x encoders differ).
    static func embeddingCheck(embedding: ModelProfile, model: ModelArchitecture) -> String? {
        embeddingCheck(name: embedding.name, base: embedding.baseArchitecture, model: model)
    }

    static func embeddingCheck(name: String, base: ModelArchitecture?, model: ModelArchitecture) -> String? {
        guard ImageFamilies.adapter(for: model).supportsEmbeddings else {
            return "Embeddings work with SD 1.5, SD 2.x and SDXL models so far."
        }
        guard let base, base != .unknown else { return nil }
        return base == model ? nil : "\(name) is an embedding for \(base.title), but the model is \(model.title)."
    }

    /// Whether a ControlNet can guide `model` (Phase 5: diffusers ControlNets for SD 1.5 and SDXL).
    static func controlNetCheck(name: String, base: ModelArchitecture?, model: ModelArchitecture) -> String? {
        guard ImageFamilies.adapter(for: model).supportsControlNet else {
            return "ControlNets work with SD 1.5 and SDXL models so far."
        }
        guard let base, base != .unknown else { return nil }
        return base == model ? nil : "\(name) is a ControlNet for \(base.title), but the model is \(model.title)."
    }

    /// For one task: whether ModelForge can run the model that way (a TI2V model can make video
    /// from text, but ModelForge doesn't feed it a start image yet).
    static func taskCheck(_ profile: ModelProfile, task: ModelTask, acceptsStartImage: Bool) -> String? {
        guard profile.category.isBaseModel else { return nil }
        if !profile.tasks.isEmpty, !profile.tasks.contains(task) {
            let can = profile.tasks.map(\.shortTitle).joined(separator: " and ")
            return "\(profile.name) is a \(can.lowercased()) model, not \(task.shortTitle.lowercased())."
        }
        if task == .imageToVideo, !acceptsStartImage {
            return "ModelForge runs \(profile.name) from text only so far; it can\u{2019}t start from a picture yet."
        }
        return nil
    }

}

extension PyTorchBackend {
    /// The engine's verdict for using `model` for `task`.
    func support(for model: RunnableModel, task: ModelTask) -> BackendSupport {
        let general = support(for: model)
        guard general == .supported else { return general }
        let accepts = model.mediaKind == .video ? Self.startImageSupport(for: model).supported : true
        if let reason = ModelCompatibility.taskCheck(model.profile, task: task, acceptsStartImage: accepts) { return .unsupported(reason) }
        return .supported
    }
}
