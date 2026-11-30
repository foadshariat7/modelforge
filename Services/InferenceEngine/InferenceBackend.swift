import AppKit
import Foundation

/// A model the engine can run: a Sendable snapshot of an `InstalledModel`.
nonisolated struct RunnableModel: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var folder: URL
    var architecture: ModelArchitecture
    var variant: WeightsVariant
    var task: ModelTask?
    var isLoRA: Bool

    init?(_ installed: InstalledModel) {
        guard let variant = installed.variant else { return nil }
        let descriptor = installed.descriptor
        id = installed.id
        name = descriptor?.name ?? installed.id
        folder = installed.folderURL
        architecture = installed.architecture
        self.variant = variant
        task = descriptor?.task
        isLoRA = installed.kind == .lora || variant.isLoRA
    }

    /// For a LoRA: the file to load.
    var loraFile: URL? {
        guard isLoRA, let file = variant.files.first(where: { $0.format == .safetensors }) else { return nil }
        return folder.appendingPathComponent(file.path)
    }

    var mediaKind: MediaKind? { task?.mediaKind ?? architecture.mediaKind }

    /// `_class_name` from a diffusers pipeline's model_index.json (e.g. "LTXPipeline").
    var pipelineClass: String? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("model_index.json")),
              let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return index["_class_name"] as? String
    }

    /// Few-step distilled models (SD/SDXL Turbo, Lightning, FLUX schnell) need different defaults.
    var isDistilled: Bool {
        ModelNaming.isDistilled(name)
    }
}

enum GenerationEvent: Sendable {
    case startingEngine
    case loadingModel
    case progress(step: Int, total: Int, preview: Data?)
    /// After the last step: "decoding" (VAE), "encoding" (writing the video file).
    case phase(String)
    case memory(current: UInt64, peak: UInt64)
    /// Cloud jobs: what's happening before or around the steps ("Waiting for a GPU…").
    case status(String)
}

nonisolated struct ImageGenerationResult: Sendable {
    var images: [URL]
    var seed: UInt32
    var seconds: Double
    /// Peak footprint of the engine process during the run.
    var peakMemoryBytes: UInt64
}

nonisolated enum BackendSupport: Equatable, Sendable {
    case supported
    case unsupported(String)
}

nonisolated enum GenerationError: LocalizedError, Equatable, Sendable {
    case engineNotInstalled
    case unsupportedModel(String)
    case outOfMemory
    case cancelled
    /// The GPU is in use by training.
    case busy(String)
    case engineStopped(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .engineNotInstalled: return "The engine isn\u{2019}t set up yet."
        case .unsupportedModel(let reason): return reason
        case .outOfMemory:
            return "Your Mac ran out of memory for this generation. Try a smaller size, fewer frames or images per run, or a lower-memory version of the model."
        case .cancelled: return "Cancelled."
        case .busy(let reason): return reason
        case .engineStopped(let details): return details
        case .failed(let message): return message
        }
    }

    /// What to do next, shown under the message.
    var recoverySuggestion: String? {
        switch self {
        case .engineNotInstalled:
            return "Set up the engine from the workspace or in Settings \u{2192} Engines."
        case .outOfMemory:
            return "Quitting other memory-hungry apps also helps. Your prompt and settings are unchanged."
        case .engineStopped:
            return "The engine restarts on the next try. If it keeps stopping, reinstall it in Settings \u{2192} Engines and check the log."
        case .failed:
            return "The engine log has the details."
        case .unsupportedModel, .cancelled, .busy:
            return nil
        }
    }

    var isMemoryRelated: Bool { self == .outOfMemory }
}

/// Friendly, specific messages with a next step (spec §12).
nonisolated enum FriendlyMessages {
    /// "LTX-Video needs about 38 GB, but this Mac has 16 GB for AI models. Try fewer frames or a smaller size."
    static func insufficientMemory(modelName: String, estimate: MemoryEstimate, budget: MemoryBudget, suggestion: String?) -> String {
        let need = ByteFormatting.estimate(estimate.recommendedBytes)
        let have = ByteFormatting.string(budget.usableBytes)
        var text = "\(modelName) needs about \(need), but this Mac has \(have) for AI models, so it will probably fail or be very slow."
        if estimate.minimumBytes < estimate.recommendedBytes, estimate.minimumBytes <= budget.usableBytes {
            text += " Loading one part at a time could fit (about \(ByteFormatting.estimate(estimate.minimumBytes))), but is much slower."
        }
        if let suggestion { text += " " + suggestion }
        return text
    }
}

/// Anything that can run generation: local engines now, cloud providers in
/// Milestone 12. The UI talks only to this protocol, so local and cloud runs
/// look the same.
@MainActor
protocol InferenceBackend: AnyObject {
    var kind: InferenceBackendKind { get }
    func support(for model: RunnableModel) -> BackendSupport
    func generateImage(_ request: ImageGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ImageGenerationResult
    func generateAudio(_ request: AudioGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> AudioGenerationResult
    func generateVideo(_ request: VideoGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> VideoGenerationResult
    func cancel()
    /// Frees the model's memory (the engine may stay running).
    func unload() async
    /// Stops the engine process entirely.
    func shutdown()
}

extension InferenceBackend {
    func generateAudio(_ request: AudioGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> AudioGenerationResult {
        throw GenerationError.unsupportedModel("This engine can\u{2019}t generate audio.")
    }

    func generateVideo(_ request: VideoGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> VideoGenerationResult {
        throw GenerationError.unsupportedModel("This engine can\u{2019}t generate video.")
    }
}
