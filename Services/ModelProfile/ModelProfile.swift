import Foundation

/// What a model file is (spec §8.1). Only base models and LoRAs are used by generation today; the
/// other categories are recognized so the Library describes them truthfully.
nonisolated enum ModelCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A complete model: a diffusers pipeline, or a single file with everything it needs.
    case checkpoint
    /// Only the denoiser (UNet or transformer), without its text encoder and VAE.
    case diffusionModel
    case textEncoder, vae, lora, controlNet, upscaler, embedding
    case unknown

    var id: String { rawValue }

    var title: String {
        switch self {
        case .checkpoint: return "Model"
        case .diffusionModel: return "Diffusion model only"
        case .textEncoder: return "Text encoder"
        case .vae: return "VAE"
        case .lora: return "LoRA"
        case .controlNet: return "ControlNet"
        case .upscaler: return "Upscaler"
        case .embedding: return "Embedding"
        case .unknown: return "Unrecognized"
        }
    }

    var pluralTitle: String {
        switch self {
        case .checkpoint: return "Models"
        case .diffusionModel: return "Diffusion models"
        case .textEncoder: return "Text encoders"
        case .vae: return "VAEs"
        case .lora: return "LoRAs"
        case .controlNet: return "ControlNets"
        case .upscaler: return "Upscalers"
        case .embedding: return "Embeddings"
        case .unknown: return "Unrecognized"
        }
    }

    /// In a sentence: "a VAE", "an upscaler".
    var phrase: String {
        switch self {
        case .checkpoint: return "a model"
        case .diffusionModel: return "a diffusion model on its own"
        case .textEncoder: return "a text encoder"
        case .vae: return "a VAE"
        case .lora: return "a LoRA"
        case .controlNet: return "a ControlNet"
        case .upscaler: return "an upscaler"
        case .embedding: return "an embedding"
        case .unknown: return "an unrecognized file"
        }
    }

    /// In a sentence, plural: "VAEs", "text encoders".
    var pluralPhrase: String {
        switch self {
        case .textEncoder, .upscaler, .embedding, .checkpoint, .diffusionModel, .unknown: return pluralTitle.lowercased()
        default: return pluralTitle
        }
    }

    /// Can be chosen where a model is loaded (workspaces, Load Model).
    var isBaseModel: Bool { self == .checkpoint || self == .diffusionModel || self == .unknown }

    /// Recognized, but no workspace or node uses this category yet.
    var isNotUsedYet: Bool { [.textEncoder, .upscaler].contains(self) }

    /// Used together with a model rather than loaded as one (Phase 5: VAEs, embeddings, ControlNets).
    var isAddOn: Bool { self == .vae || self == .embedding || self == .controlNet }
}

/// How sure detection is.
nonisolated enum DetectionConfidence: String, Codable, Sendable, Comparable {
    case guess, likely, certain

    static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    private var rank: Int { switch self { case .guess: 0; case .likely: 1; case .certain: 2 } }
}

/// How the weights are stored.
nonisolated struct QuantizationInfo: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// fp32, fp16 or bf16.
        case full
        case fp8
        /// fp8 with per-tensor scales (ComfyUI "fp8_scaled").
        case fp8Scaled
        case nvfp4
        case int8
        /// bitsandbytes 4-bit (NF4/FP4).
        case bitsAndBytes4
        case gptq, awq, gguf, mlx
        case unknown
    }

    var kind: Kind
    /// "bf16", "fp8 (scaled)", "GGUF Q4_K_M", "MLX 4-bit".
    var label: String

    var isQuantized: Bool { kind != .full && kind != .unknown }

    static let unknown = QuantizationInfo(kind: .unknown, label: "unknown")
}

/// Wan 2.2's mixture-of-experts: the high-noise expert shapes the start of sampling, the low-noise
/// expert the end. A diffusers pipeline holds both; ComfyUI ships them as two files.
nonisolated struct ExpertInfo: Equatable, Sendable {
    enum Layout: Equatable, Sendable {
        /// Both experts in one pipeline (`transformer` + `transformer_2`).
        case bothInPipeline
        /// This file is one expert; the other must be installed too.
        case single(ExpertRole)
    }

    enum ExpertRole: String, Sendable {
        case highNoise, lowNoise
        var title: String { self == .highNoise ? "high-noise" : "low-noise" }
        var other: ExpertRole { self == .highNoise ? .lowNoise : .highNoise }
    }

    var layout: Layout
    /// The installed model holding the other expert, once paired.
    var pairedWith: String?
}

/// Everything ModelForge knows about one model version (spec §8.2), derived from its descriptor,
/// variant and files. Pure and `Sendable`; built by `ModelProfiler`.
nonisolated struct ModelProfile: Equatable, Sendable {
    var id: String
    var name: String
    var category: ModelCategory
    var categoryConfidence: DetectionConfidence
    var architecture: ModelArchitecture
    /// "2.2" for Wan 2.2, "1.5" for HunyuanVideo 1.5, when known.
    var familyVersion: String?
    /// What the model can do (a TI2V model can do both text-to-video and image-to-video).
    var tasks: [ModelTask]
    /// "5B", "14B", "A14B" when known.
    var sizeLabel: String?
    var format: ModelFormat?
    var isPipeline: Bool
    var quantization: QuantizationInfo
    var experts: ExpertInfo?
    /// For LoRAs and other add-ons: the family they're made for.
    var baseArchitecture: ModelArchitecture?
    var diskBytes: UInt64
    var license: LicenseInfo?
    var source: ModelSourceKind?
    var path: URL?
    /// Facts worth showing (for example "Not yet run in ModelForge").
    var notes: [String] = []

    var mediaKind: MediaKind? {
        if let task = tasks.first { return task.mediaKind }
        return architecture.mediaKind
    }

    /// "Wan 2.2", "SDXL".
    var familyTitle: String {
        guard architecture != .unknown else { return "Unknown family" }
        if architecture == .ltx2, let familyVersion { return "LTX-\(familyVersion)" }
        if let familyVersion, !architecture.title.contains(familyVersion) { return "\(architecture.title) \(familyVersion)" }
        return architecture.title
    }

    /// "Wan 2.2 · Image to Video · A14B · high-noise expert".
    var summary: String {
        if !category.isBaseModel {
            let base = baseArchitecture.map { " for \($0.title)" } ?? ""
            return category.title + base
        }
        var parts = [familyTitle]
        if !tasks.isEmpty { parts.append(tasks.map(\.shortTitle).joined(separator: " + ")) }
        if let sizeLabel { parts.append(sizeLabel) }
        if case .single(let role)? = experts?.layout { parts.append("\(role.title) expert") }
        return parts.joined(separator: " \u{00B7} ")
    }
}

nonisolated extension ModelTask {
    /// "T2V", "I2V", "T2I"… for compact labels.
    var shortTitle: String {
        switch self {
        case .textToImage: return "Text to Image"
        case .imageToImage: return "Image to Image"
        case .textToVideo: return "Text to Video"
        case .imageToVideo: return "Image to Video"
        case .textToAudio: return "Text to Audio"
        }
    }
}
