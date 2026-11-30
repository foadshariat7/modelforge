import Foundation

/// What one image model family needs and can do (Phase 5, §9 "adapters rather than hardcoding").
///
/// This is the single place for family behavior: starting settings, samplers, latent facts and
/// which features (VAE swap, embeddings, fine nodes, ControlNet) the engine supports for the
/// family. The worker receives `workerFacts` with each request instead of guessing from class
/// names. Whether a particular *file* can run is still decided only by `ModelCompatibility`.
nonisolated struct ImageFamilyAdapter: Equatable, Sendable {
    var architecture: ModelArchitecture
    /// Starting steps and guidance.
    var steps: Int
    var guidance: Double
    /// Few-step distilled models (Turbo, Lightning, schnell): steps, with guidance off.
    var distilledSteps: Int
    var schedulers: [ImageScheduler]
    /// Latent channels (4 for SD-family VAEs, 16 for FLUX and SD 3).
    var latentChannels: Int
    /// Pixels per latent pixel.
    var vaeScaleFactor: Int = 8
    /// Latent → RGB projection for live previews ("sd", "sdxl"), nil when the engine has none.
    var preview: String?
    /// VAEs are interchangeable within a group: SD 1.x and SD 2.x share one.
    var vaeGroup: String
    var supportsVAESwap: Bool
    var supportsEmbeddings: Bool
    /// Encode Prompt, Sample, Decode and the other fine-grained nodes.
    var supportsFineNodes: Bool
    var supportsControlNet: Bool
    /// diffusers ControlNet pipeline class, when ControlNet is supported.
    var controlNetPipeline: String?

    /// Sizes must be a multiple of this (one latent pixel).
    var sizeMultiple: Int { vaeScaleFactor }

    /// The facts the worker needs for this family.
    var workerFacts: JSONValue {
        var facts: [String: JSONValue] = [
            "architecture": .string(architecture.rawValue),
            "latent_channels": .number(Double(latentChannels)),
            "vae_scale_factor": .number(Double(vaeScaleFactor)),
        ]
        facts["preview"] = preview.map { .string($0) } ?? .null
        if let controlNetPipeline { facts["controlnet_pipeline"] = .string(controlNetPipeline) }
        return .object(facts)
    }
}

nonisolated enum ImageFamilies {
    private static let sdSamplers = ImageScheduler.allCases

    /// Every family ModelForge knows how to run as an image model.
    static let all: [ImageFamilyAdapter] = [
        ImageFamilyAdapter(architecture: .sd15, steps: 25, guidance: 7.5, distilledSteps: 1, schedulers: sdSamplers,
                           latentChannels: 4, preview: "sd", vaeGroup: "sd", supportsVAESwap: true, supportsEmbeddings: true,
                           supportsFineNodes: true, supportsControlNet: true, controlNetPipeline: "StableDiffusionControlNetPipeline"),
        ImageFamilyAdapter(architecture: .sd2, steps: 25, guidance: 7.5, distilledSteps: 1, schedulers: sdSamplers,
                           latentChannels: 4, preview: "sd", vaeGroup: "sd", supportsVAESwap: true, supportsEmbeddings: true,
                           supportsFineNodes: true, supportsControlNet: false),
        ImageFamilyAdapter(architecture: .sdxl, steps: 30, guidance: 5.0, distilledSteps: 4, schedulers: sdSamplers,
                           latentChannels: 4, preview: "sdxl", vaeGroup: "sdxl", supportsVAESwap: true, supportsEmbeddings: true,
                           supportsFineNodes: true, supportsControlNet: true, controlNetPipeline: "StableDiffusionXLControlNetPipeline"),
        ImageFamilyAdapter(architecture: .sd3, steps: 28, guidance: 7.0, distilledSteps: 1, schedulers: [.default],
                           latentChannels: 16, preview: nil, vaeGroup: "sd3", supportsVAESwap: false, supportsEmbeddings: false,
                           supportsFineNodes: false, supportsControlNet: false),
        ImageFamilyAdapter(architecture: .flux1, steps: 28, guidance: 3.5, distilledSteps: 4, schedulers: [.default],
                           latentChannels: 16, preview: nil, vaeGroup: "flux", supportsVAESwap: false, supportsEmbeddings: false,
                           supportsFineNodes: false, supportsControlNet: false),
        ImageFamilyAdapter(architecture: .flux2, steps: 28, guidance: 3.5, distilledSteps: 1, schedulers: [.default],
                           latentChannels: 32, preview: nil, vaeGroup: "flux2", supportsVAESwap: false, supportsEmbeddings: false,
                           supportsFineNodes: false, supportsControlNet: false),
    ]

    /// Families without an entry (unknown image models) get conservative settings and no extras.
    static func fallback(_ architecture: ModelArchitecture) -> ImageFamilyAdapter {
        ImageFamilyAdapter(architecture: architecture, steps: 25, guidance: 7.0, distilledSteps: 1, schedulers: [.default],
                           latentChannels: 4, preview: nil, vaeGroup: architecture.rawValue, supportsVAESwap: false,
                           supportsEmbeddings: false, supportsFineNodes: false, supportsControlNet: false)
    }

    static func adapter(for architecture: ModelArchitecture) -> ImageFamilyAdapter {
        all.first { $0.architecture == architecture } ?? fallback(architecture)
    }

    /// Families that have fine-grained nodes, for messages ("SD 1.5, SD 2.x and SDXL").
    static var fineNodeFamilies: [ModelArchitecture] { all.filter(\.supportsFineNodes).map(\.architecture) }
}
