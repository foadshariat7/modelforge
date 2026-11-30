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
        switch architecture {
        case .sd15, .sd2, .sdxl: return allCases
        default: return [.default]
        }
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

    /// Sensible starting settings per family.
    static func defaults(for model: RunnableModel) -> ImageGenerationRequest {
        let size = EstimateSettings.defaults(for: model.architecture, mediaKind: .image, modelName: model.name)
        var request = ImageGenerationRequest(prompt: "", width: size.width, height: size.height, steps: 25, guidance: 7.0)
        switch model.architecture {
        case .sd15, .sd2: request.steps = 25; request.guidance = 7.5
        case .sdxl: request.steps = 30; request.guidance = 5.0
        case .sd3: request.steps = 28; request.guidance = 7.0
        case .flux1, .flux2: request.steps = 28; request.guidance = 3.5
        default: break
        }
        if model.isDistilled {
            request.steps = model.architecture == .flux1 ? 4 : (model.architecture == .sdxl ? 4 : 1)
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
