import Foundation

/// Samplers ("schedulers" in diffusers). Only UNet-based families (SD 1.x/2.x,
/// SDXL) can switch; flow-matching models (FLUX, SD3) use their own.
nonisolated enum ImageScheduler: String, Codable, CaseIterable, Identifiable, Sendable {
    case `default`
    case euler, eulerAncestral = "euler_a", dpmpp2m = "dpmpp_2m", dpmpp2mKarras = "dpmpp_2m_karras"
    case unipc, ddim, heun, lcm

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return "Model default"
        case .euler: return "Euler"
        case .eulerAncestral: return "Euler Ancestral"
        case .dpmpp2m: return "DPM++ 2M"
        case .dpmpp2mKarras: return "DPM++ 2M Karras"
        case .unipc: return "UniPC"
        case .ddim: return "DDIM"
        case .heun: return "Heun"
        case .lcm: return "LCM"
        }
    }

    static func available(for architecture: ModelArchitecture) -> [ImageScheduler] {
        ImageFamilies.adapter(for: architecture).schedulers
    }
}

/// A LoRA applied to a generation.
nonisolated struct LoRASelection: Codable, Hashable, Identifiable, Sendable {
    /// Installed model id of the LoRA.
    var id: String
    var name: String
    /// The LoRA's .safetensors file.
    var path: URL
    /// Strength, typically 0–1 (negative values invert the effect).
    var weight: Double = 0.8
    /// Stored size, added to the memory estimate.
    var sizeBytes: UInt64 = 0
}

/// A standalone VAE used instead of the model's own (Phase 5).
nonisolated struct VAESelection: Codable, Hashable, Identifiable, Sendable {
    /// Installed model id of the VAE.
    var id: String
    var name: String
    /// The VAE's folder (a diffusers `vae` folder or the folder holding a single file).
    var folder: URL
    /// The weight file, for single-file VAEs.
    var singleFile: String?
    /// The family the VAE was made for (decides the config for single files).
    var architecture: ModelArchitecture
    var sizeBytes: UInt64 = 0
}

/// A textual-inversion embedding: used in a prompt through its token (Phase 5).
nonisolated struct EmbeddingSelection: Codable, Hashable, Identifiable, Sendable {
    /// Installed model id of the embedding.
    var id: String
    var name: String
    var path: URL
    /// The word that brings the embedding into a prompt (the file's name by default).
    var token: String
    var sizeBytes: UInt64 = 0

    /// A token made from a file name: letters, digits, `-` and `_` only.
    static func token(for name: String) -> String {
        let allowed = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_" }
        let token = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return token.isEmpty ? "embedding" : token
    }
}

/// A ControlNet guiding the picture with a guide image (Phase 5).
nonisolated struct ControlSelection: Codable, Hashable, Sendable {
    /// Installed model id of the ControlNet.
    var id: String
    var name: String
    var folder: URL
    /// The guide picture (copied into ModelForge's inputs folder).
    var image: URL
    /// How strongly it guides (diffusers' `controlnet_conditioning_scale`).
    var strength: Double = 1.0
    /// Turn the picture into Canny edges first (for Canny ControlNets).
    var detectEdges = true
    var sizeBytes: UInt64 = 0
}

nonisolated struct ImageGenerationRequest: Codable, Equatable, Sendable {
    var prompt: String
    var negativePrompt: String = ""
    var width: Int
    var height: Int
    var steps: Int
    var guidance: Double?
    /// nil picks a random seed (reported back in the result).
    var seed: UInt32?
    var batchSize: Int = 1
    var scheduler: ImageScheduler = .default
    var loras: [LoRASelection] = []
    /// Image-to-image: start from this picture instead of noise.
    var initImage: URL?
    /// How much to change the start image (0 = keep, 1 = ignore it).
    var strength: Double = 0.6
    /// A standalone VAE instead of the model's own (Phase 5). Optional, like every field added
    /// after the first release, so requests saved earlier still decode.
    var vae: VAESelection?
    /// Textual-inversion embeddings available to the prompts (Phase 5).
    var embeddings: [EmbeddingSelection]?
    /// A ControlNet and its guide image (Phase 5).
    var control: ControlSelection?

    /// Sensible starting settings per family (from `ImageFamilies`).
    static func defaults(for model: RunnableModel) -> ImageGenerationRequest {
        let size = EstimateSettings.defaults(for: model.architecture, mediaKind: .image, modelName: model.name)
        let family = ImageFamilies.adapter(for: model.architecture)
        var request = ImageGenerationRequest(prompt: "", width: size.width, height: size.height, steps: family.steps,
                                             guidance: family.guidance)
        if model.isDistilled {
            request.steps = family.distilledSteps
            request.guidance = 0
        }
        return request
    }

    /// Memory-relevant settings for the estimator.
    func estimateSettings(for architecture: ModelArchitecture) -> EstimateSettings {
        var settings = EstimateSettings.defaults(for: architecture, mediaKind: .image)
        settings.width = width
        settings.height = height
        settings.batchSize = batchSize
        settings.guidance = (guidance ?? 0) > 1
        settings.attentionSlicing = EstimateSettings.usesAttentionSlicing(architecture, megapixels: settings.megapixels)
        return settings
    }
}

/// Where a job runs. Cloud arrives with the optional Cloud module (Milestone 12).
nonisolated enum RunTarget: String, Codable, CaseIterable, Sendable {
    case local, cloud

    var title: String {
        switch self {
        case .local: return "This Mac"
        case .cloud: return "Cloud"
        }
    }
}
