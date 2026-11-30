import Foundation
import ImageIO

/// What a model handle stands for in the coarse nodes: an installed model plus the LoRAs applied
/// to it. Nothing is loaded when the handle is made; the engine loads the model when a generation
/// node runs, keeps one model resident and unloads it after the idle timeout, as for the
/// workspaces.
nonisolated struct ModelSpec: Equatable, Sendable {
    var model: RunnableModel
    var loras: [LoRASelection] = []
    /// Embeddings added by Load Embedding (fine-grained nodes, Phase 5).
    var embeddings: [EmbeddingSelection] = []
}

/// Turns a generation node into the same request the Image, Video or Audio screen would build.
/// Pure, so each node type is tested without an engine.
///
/// Settings the model family tunes (size, steps, guidance, frames, duration) come from the node
/// only when the user changed them; otherwise the model's recommended values apply, as in the
/// workspaces. A distilled model therefore gets its 4 steps unless the node says otherwise.
nonisolated enum WorkflowRequestBuilder {
    nonisolated enum BuildError: LocalizedError, Equatable {
        case missingInput(String)
        case wrongMedia(String)
        case unknownNode(String)

        var errorDescription: String? {
            switch self {
            case .missingInput(let message), .wrongMedia(let message): return message
            case .unknownNode(let name): return "\(name) isn\u{2019}t a generation node."
            }
        }
    }

    static let generationTypes: Set<NodeTypeID> = [
        BuiltInNodes.textToImage, BuiltInNodes.imageToImage, BuiltInNodes.textToVideo, BuiltInNodes.imageToVideo, BuiltInNodes.videoToVideo,
        BuiltInNodes.textToAudio,
    ]

    /// - Parameters:
    ///   - explicit: the values set on the node (`WorkflowNode.parameters`).
    ///   - parameters: the same with the definition's defaults applied.
    ///   - inputs: the connected inputs (prompt, negative, seed, image).
    ///   - imageSize: pixel size of a start image (injected for tests).
    static func payload(type: NodeTypeID, explicit: [String: ParameterValue], parameters: [String: ParameterValue],
                        inputs: [String: WorkflowValue], spec: ModelSpec,
                        imageSize: (URL) -> CGSize? = pixelSize) throws -> GenerationPayload {
        let model = spec.model
        func tuned(_ id: String) -> Double? { explicit[id]?.numberValue }
        func value(_ id: String) -> Double? { parameters[id]?.numberValue }
        let prompt = inputs["prompt"].flatMap { if case .string(let text) = $0 { return text } else { return nil } } ?? ""
        let negative = inputs["negative"].flatMap { if case .string(let text) = $0 { return text } else { return nil } }
        let seed = inputs["seed"].flatMap { if case .number(let number) = $0 { return seedValue(number) } else { return nil } }

        func image(_ port: String) throws -> URL {
            guard case .media(let urls, .image)? = inputs[port], let first = urls.first else {
                throw BuildError.missingInput("Connect a picture to Start Image.")
            }
            return first
        }

        switch type {
        case BuiltInNodes.textToImage, BuiltInNodes.imageToImage:
            guard model.mediaKind == .image || model.mediaKind == nil else {
                throw BuildError.wrongMedia("\(model.name) doesn\u{2019}t make pictures.")
            }
            var request = ImageGenerationRequest.defaults(for: model)
            request.prompt = prompt
            if let negative { request.negativePrompt = negative }
            request.seed = seed
            request.loras = spec.loras
            if let steps = tuned("steps") { request.steps = Int(steps) }
            if let guidance = tuned("guidance") { request.guidance = guidance }
            if type == BuiltInNodes.textToImage {
                if let width = tuned("width") { request.width = Int(width) }
                if let height = tuned("height") { request.height = Int(height) }
                request.batchSize = Int(value("count") ?? 1)
            } else {
                let start = try image("image")
                request.initImage = start
                request.strength = value("strength") ?? 0.6
                // Work at the start image's proportions, no larger than the model's usual size.
                if let size = imageSize(start), size.width > 0, size.height > 0 {
                    let limit = Double(max(request.width, request.height))
                    let scale = min(1, limit / Double(max(size.width, size.height)))
                    request.width = max(64, Int(Double(size.width) * scale) / 8 * 8)
                    request.height = max(64, Int(Double(size.height) * scale) / 8 * 8)
                }
            }
            return .image(request)

        case BuiltInNodes.textToVideo, BuiltInNodes.imageToVideo, BuiltInNodes.videoToVideo:
            guard model.mediaKind == .video else { throw BuildError.wrongMedia("\(model.name) doesn\u{2019}t make video.") }
            var request = VideoGenerationRequest.defaults(for: model)
            if !spec.loras.isEmpty { request.loras = spec.loras }
            request.prompt = prompt
            if let negative { request.negativePrompt = negative }
            request.seed = seed
            if let steps = tuned("steps") { request.steps = Int(steps) }
            if let guidance = tuned("guidance") { request.guidance = guidance }
            if let frames = tuned("frames") { request.frames = Int(frames) }
            if type == BuiltInNodes.textToVideo {
                if let width = tuned("width") { request.width = Int(width) }
                if let height = tuned("height") { request.height = Int(height) }
            } else if type == BuiltInNodes.videoToVideo {
                guard case .media(let urls, .video)? = inputs["video"], let source = urls.first else {
                    throw BuildError.missingInput("Connect a clip to Source Video.")
                }
                request.sourceVideo = source
                request.strength = value("strength") ?? 0.7
            } else {
                request.startImage = try image("image")
            }
            return .video(request.normalized(for: model))

        case BuiltInNodes.textToAudio:
            guard model.mediaKind == .audio else { throw BuildError.wrongMedia("\(model.name) doesn\u{2019}t make audio.") }
            var request = AudioGenerationRequest.defaults(for: model)
            request.prompt = prompt
            if let negative { request.negativePrompt = negative }
            request.seed = seed
            if let guidance = tuned("guidance") { request.guidance = guidance }
            if let duration = tuned("duration") {
                let longest = AudioGenerationRequest.maxDuration(for: model.architecture)
                guard duration <= longest else {
                    throw BuildError.wrongMedia("\(model.name) makes clips up to \(Int(longest)) seconds. Set Duration to \(Int(longest)) or less.")
                }
                request.durationSeconds = duration
            }
            return .audio(request)

        default:
            throw BuildError.unknownNode(type.rawValue)
        }
    }

    /// The model's recommended values for the settings it tunes, as the inspector shows them for
    /// settings the user hasn't changed.
    static func recommended(type: NodeTypeID, model: RunnableModel) -> [String: Double] {
        switch type {
        case ImageNodes.sample:
            let request = ImageGenerationRequest.defaults(for: model)
            var values: [String: Double] = ["steps": Double(request.steps)]
            if let guidance = request.guidance { values["guidance"] = guidance }
            return values
        case BuiltInNodes.textToImage, BuiltInNodes.imageToImage:
            let request = ImageGenerationRequest.defaults(for: model)
            var values: [String: Double] = ["steps": Double(request.steps)]
            if let guidance = request.guidance { values["guidance"] = guidance }
            if type == BuiltInNodes.textToImage {
                values["width"] = Double(request.width)
                values["height"] = Double(request.height)
            }
            return values
        case BuiltInNodes.textToVideo, BuiltInNodes.imageToVideo, BuiltInNodes.videoToVideo:
            let request = VideoGenerationRequest.defaults(for: model).normalized(for: model)
            var values: [String: Double] = ["steps": Double(request.steps), "guidance": request.guidance, "frames": Double(request.frames)]
            if type == BuiltInNodes.textToVideo {
                values["width"] = Double(request.width)
                values["height"] = Double(request.height)
            }
            return values
        case BuiltInNodes.textToAudio:
            let request = AudioGenerationRequest.defaults(for: model)
            return ["duration": request.durationSeconds, "guidance": request.guidance]
        default:
            return [:]
        }
    }

    /// The memory the run is expected to need, as the workspaces estimate it.
    static func estimatedBytes(_ payload: GenerationPayload, spec: ModelSpec) -> UInt64 {
        let model = spec.model
        let settings: EstimateSettings
        switch payload {
        case .image(let request): settings = request.estimateSettings(for: model.architecture)
        case .video(let request): settings = request.estimateSettings(for: model.architecture)
        case .audio(let request): settings = request.estimateSettings(for: model.architecture)
        }
        let estimate = MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: model.mediaKind,
                                                settings: settings)
        return estimate.recommendedBytes + spec.loras.reduce(0) { $0 + $1.sizeBytes }
    }

    /// A connected number as a seed (clamped to the engine's 32-bit range).
    static func seedValue(_ number: Double) -> UInt32 {
        guard number.isFinite else { return 0 }
        return UInt32(min(max(number.rounded(), 0), Double(UInt32.max)))
    }

    static func pixelSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        return CGSize(width: width, height: height)
    }
}
