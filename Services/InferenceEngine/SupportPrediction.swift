import Foundation

/// Before download: whether ModelForge's engine is expected to run a model version, judged from
/// its family and file layout. It mirrors `PyTorchBackend.support(for:)`, which has the final say
/// once the files are on disk, so the wording is "expected", never "verified".
nonisolated enum SupportPrediction: Equatable, Sendable {
    case expected
    case unsupported(String)
    case unknown

    static let videoFamilies: Set<ModelArchitecture> = [.wan, .ltxVideo, .ltx2, .cogVideoX, .hunyuanVideo]
    static let audioFamilies: Set<ModelArchitecture> = [.musicGen, .stableAudio, .audioLDM2]

    /// With the source's metadata: the shared compatibility rules first (category, quantization,
    /// experts), then the engine's layout rules.
    static func predict(descriptor: ModelDescriptor, architecture: ModelArchitecture, mediaKind: MediaKind?,
                        variant: WeightsVariant) -> SupportPrediction {
        if !variant.isLoRA {
            let profile = ModelProfiler.profile(ProfileInputs(descriptor: descriptor, variant: variant,
                                                              id: descriptor.id + "#" + variant.id, architecture: architecture))
            if let reason = ModelCompatibility.identityCheck(profile) { return .unsupported(reason) }
            let layout = predict(architecture: architecture, mediaKind: mediaKind, variant: variant)
            guard layout == .expected else { return layout }
            if let reason = ModelCompatibility.quantizationCheck(profile) { return .unsupported(reason) }
            return layout
        }
        return predict(architecture: architecture, mediaKind: mediaKind, variant: variant)
    }

    static func predict(architecture: ModelArchitecture, mediaKind: MediaKind?, variant: WeightsVariant) -> SupportPrediction {
        if variant.isLoRA { return .unknown } // depends on the base model it's used with
        let isPipeline = variant.id == "pipeline"
        let formats = Set(variant.files.map(\.format)).subtracting([.other])
        switch mediaKind ?? architecture.mediaKind {
        case .image?:
            if architecture == .unknown { return .unknown }
            if isPipeline { return .expected }
            if formats.contains(.gguf) { return .unsupported("GGUF image checkpoints need an MLX engine, which ModelForge doesn\u{2019}t have yet.") }
            if formats.contains(.coreML) || formats.contains(.onnx) {
                return .unsupported("Core ML and ONNX models aren\u{2019}t supported yet.")
            }
            guard SingleFileConfigs.family(for: architecture) != nil else {
                return .unsupported("Single-file \(architecture.title) checkpoints aren\u{2019}t supported; choose the full pipeline version.")
            }
            return .expected
        case .video?:
            guard videoFamilies.contains(architecture) else {
                return architecture == .unknown ? .unknown : .unsupported("\(architecture.title) video models aren\u{2019}t supported yet.")
            }
            return isPipeline ? .expected : .unsupported("Video models run as complete pipelines; choose the full pipeline version.")
        case .audio?:
            if audioFamilies.contains(architecture) { return .expected }
            return architecture == .unknown ? .unknown : .unsupported("\(architecture.title) isn\u{2019}t supported yet.")
        case nil:
            return .unknown
        }
    }
}
