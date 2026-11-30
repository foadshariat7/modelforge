import Foundation

// MARK: - Task & media

/// What a model generates. Raw values are Hugging Face `pipeline_tag`s.
nonisolated enum ModelTask: String, Codable, CaseIterable, Identifiable, Sendable {
    case textToImage = "text-to-image"
    case imageToImage = "image-to-image"
    case textToVideo = "text-to-video"
    case imageToVideo = "image-to-video"
    case textToAudio = "text-to-audio"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .textToImage: return "Text to Image"
        case .imageToImage: return "Image to Image"
        case .textToVideo: return "Text to Video"
        case .imageToVideo: return "Image to Video"
        case .textToAudio: return "Text to Music & Audio"
        }
    }

    var mediaKind: MediaKind {
        switch self {
        case .textToImage, .imageToImage: return .image
        case .textToVideo, .imageToVideo: return .video
        case .textToAudio: return .audio
        }
    }
}

nonisolated enum MediaKind: String, Codable, Sendable {
    case image, video, audio
}

// MARK: - Architecture

/// Model families ModelForge knows how to reason about. Extend by adding a case,
/// its detection rules in `ArchitectureDetector`, and its activation profile in
/// `MemoryEstimator`.
nonisolated enum ModelArchitecture: String, Codable, CaseIterable, Sendable {
    case sd15, sd2, sdxl, sd3, flux1, flux2
    case wan, ltxVideo, ltx2, cogVideoX, hunyuanVideo
    case musicGen, stableAudio, aceStep, audioLDM2
    case unknown

    var title: String {
        switch self {
        case .sd15: return "SD 1.5"
        case .sd2: return "SD 2.x"
        case .sdxl: return "SDXL"
        case .sd3: return "SD 3.x"
        case .flux1: return "FLUX.1"
        case .flux2: return "FLUX.2"
        case .wan: return "Wan"
        case .ltxVideo: return "LTX-Video"
        case .ltx2: return "LTX-2"
        case .cogVideoX: return "CogVideoX"
        case .hunyuanVideo: return "HunyuanVideo"
        case .musicGen: return "MusicGen"
        case .stableAudio: return "Stable Audio"
        case .aceStep: return "ACE-Step"
        case .audioLDM2: return "AudioLDM 2"
        case .unknown: return "Unknown"
        }
    }

    var mediaKind: MediaKind? {
        switch self {
        case .sd15, .sd2, .sdxl, .sd3, .flux1, .flux2: return .image
        case .wan, .ltxVideo, .ltx2, .cogVideoX, .hunyuanVideo: return .video
        case .musicGen, .stableAudio, .aceStep, .audioLDM2: return .audio
        case .unknown: return nil
        }
    }

    /// Flagged in the UI as needing a lot of memory regardless of variant.
    var isHighMemory: Bool {
        switch self {
        case .hunyuanVideo, .wan, .cogVideoX, .flux1, .flux2, .ltx2: return true
        default: return false
        }
    }

    /// Whether LoRA training is planned for this family (Training module, Milestone 11).
    var isTrainable: Bool {
        switch self {
        case .sd15, .sdxl, .flux1: return true
        default: return false
        }
    }
}

// MARK: - Files & formats

nonisolated enum ModelFormat: String, Codable, CaseIterable, Sendable {
    case safetensors, gguf, pickle, coreML, onnx, other

    init(path: String) {
        let lower = path.lowercased()
        if lower.hasSuffix(".safetensors") { self = .safetensors }
        else if lower.hasSuffix(".gguf") { self = .gguf }
        else if lower.hasSuffix(".ckpt") || lower.hasSuffix(".bin") || lower.hasSuffix(".pt") || lower.hasSuffix(".pth") { self = .pickle }
        else if lower.contains(".mlpackage") || lower.contains(".mlmodelc") { self = .coreML }
        else if lower.hasSuffix(".onnx") { self = .onnx }
        else { self = .other }
    }

    var title: String {
        switch self {
        case .safetensors: return "safetensors"
        case .gguf: return "GGUF"
        case .pickle: return "Pickle (.ckpt/.bin)"
        case .coreML: return "Core ML"
        case .onnx: return "ONNX"
        case .other: return "Other"
        }
    }

    /// Pickle files can run arbitrary code when loaded (see Security, spec §7).
    var canExecuteCode: Bool { self == .pickle }
}

nonisolated struct ModelFile: Codable, Hashable, Sendable {
    /// Path inside the repository, e.g. "transformer/diffusion_pytorch_model-00001-of-00003.safetensors".
    var path: String
    var sizeBytes: UInt64
    /// SHA-256 for LFS files (used for download verification in Milestone 3).
    var sha256: String?
    /// Where to fetch the file when the source doesn't derive it from the path
    /// (Civitai download links, direct URLs, local files).
    var downloadURL: URL? = nil

    var format: ModelFormat { ModelFormat(path: path) }

    /// A path that stays inside the model's folder: relative, no `..`, no home
    /// shortcut or control characters. Listings come from servers, so a crafted
    /// "../../.zshrc" must never be written (checked when planning and again when saving).
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "\u{7F}" }) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    var hasSafePath: Bool { Self.isSafeRelativePath(path) }
    var fileName: String { (path as NSString).lastPathComponent }
    var directory: String { (path as NSString).deletingLastPathComponent }
}

// MARK: - Source metadata

nonisolated enum ModelSourceKind: String, Codable, CaseIterable, Sendable {
    case huggingFace, civitai, url, local

    var title: String {
        switch self {
        case .huggingFace: return "Hugging Face"
        case .civitai: return "Civitai"
        case .url: return "URL"
        case .local: return "Local Files"
        }
    }
}

/// Hugging Face gating. `auto` grants access instantly after accepting the
/// license on the website; `manual` needs the author's approval.
nonisolated enum GatedStatus: String, Codable, Sendable {
    case open, automatic, manual
}

nonisolated struct LicenseInfo: Codable, Hashable, Sendable {
    /// SPDX-like identifier as reported by the source, e.g. "apache-2.0".
    var identifier: String
    var url: URL?

    var displayName: String {
        switch identifier.lowercased() {
        case "apache-2.0": return "Apache 2.0"
        case "modelforge-trained": return "Yours (trained in ModelForge; the base model\u{2019}s license also applies)"
        case "mit": return "MIT"
        case "openrail", "openrail++": return identifier.uppercased()
        case "creativeml-openrail-m": return "CreativeML OpenRAIL-M"
        case "other": return "Custom license"
        case "civitai": return "Civitai model license"
        case "cc-by-nc-4.0": return "CC BY-NC 4.0 (non-commercial)"
        case "cc-by-4.0": return "CC BY 4.0"
        case "cc-by-sa-4.0": return "CC BY-SA 4.0"
        case "sai-nc-community": return "Stability AI Community (non-commercial)"
        case "stabilityai-ai-community": return "Stability AI Community"
        case "flux-1-dev-non-commercial-license": return "FLUX.1 [dev] Non-Commercial"
        case "llama2", "llama3", "llama3.1": return identifier.capitalized + " Community License"
        case "bigscience-openrail-m": return "BigScience OpenRAIL-M"
        case "bsd-3-clause": return "BSD 3-Clause"
        case "unknown": return "Unknown \u{2014} check the source"
        default: return identifier
        }
    }
}

nonisolated enum InferenceBackendKind: String, Codable, CaseIterable, Sendable {
    case mlx, coreML, pytorchMPS, cloud

    var title: String {
        switch self {
        case .mlx: return "MLX"
        case .coreML: return "Core ML"
        case .pytorchMPS: return "PyTorch (MPS)"
        case .cloud: return "Cloud"
        }
    }
}

// MARK: - Naming

nonisolated enum ModelNaming {
    /// Few-step distilled models (Turbo, Lightning, schnell, LCM): run without guidance, often at 512².
    static func isDistilled(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["turbo", "lightning", "schnell", "lcm", "distilled"].contains { lower.contains($0) }
    }
}

// MARK: - Descriptor

/// One version of a model on a source that versions models separately (Civitai).
nonisolated struct ModelVersionRef: Codable, Hashable, Identifiable, Sendable {
    /// The `sourceID` of that version's descriptor.
    var id: String
    var name: String
    var baseModel: String?
}

/// The unified description every `ModelSource` returns.
nonisolated struct ModelDescriptor: Identifiable, Hashable, Codable, Sendable {
    /// Globally unique: "<source>:<source id>", e.g. "huggingFace:black-forest-labs/FLUX.1-schnell".
    var id: String { "\(source.rawValue):\(sourceID)" }

    var source: ModelSourceKind
    /// The id within its source, e.g. a Hugging Face repo id.
    var sourceID: String
    var name: String
    var author: String?
    var task: ModelTask?
    var architecture: ModelArchitecture
    var libraryName: String?
    var tags: [String]
    var downloads: Int?
    var likes: Int?
    var lastModified: Date?
    var gated: GatedStatus
    var license: LicenseInfo?
    /// Exact revision (commit SHA) the file list belongs to.
    var revision: String?
    var webURL: URL?
    /// Empty until `fetchMetadata` runs.
    var files: [ModelFile]
    /// Diffusers pipeline class (e.g. "FluxPipeline") when the source reports it.
    var pipelineClassName: String? = nil
    /// Other versions of the same model (Civitai), newest first.
    var versions: [ModelVersionRef]? = nil
    /// A safe-for-work preview picture, when the source has one.
    var previewImageURL: URL? = nil
    /// Words that activate a LoRA's style or subject (Civitai "trigger words").
    var triggerWords: [String]? = nil

    var formats: Set<ModelFormat> {
        Set(files.map(\.format).filter { $0 != .other })
    }

    var containsPickleFiles: Bool { formats.contains(.pickle) && !formats.contains(.safetensors) }

    /// Backends that can plausibly run this model locally. Refined per backend in Milestone 4+.
    var compatibleBackends: [InferenceBackendKind] {
        var result: [InferenceBackendKind] = []
        let lowerTags = Set(tags.map { $0.lowercased() })
        if libraryName == "mlx" || lowerTags.contains("mlx") || [.flux1, .sdxl, .sd15, .musicGen].contains(architecture) {
            result.append(.mlx)
        }
        if formats.contains(.coreML) || lowerTags.contains("coreml") { result.append(.coreML) }
        if libraryName == "diffusers" || libraryName == "transformers" || formats.contains(.safetensors) {
            result.append(.pytorchMPS)
        }
        return result
    }

    var isTrainable: Bool { architecture.isTrainable }
}
