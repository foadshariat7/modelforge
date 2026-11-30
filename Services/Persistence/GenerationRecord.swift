import Foundation
import SwiftData

/// One finished generation: its files plus everything needed to reproduce it.
@Model
final class GenerationRecord {
    enum Kind: String, Codable, CaseIterable { case image, video, audio }

    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var kindRaw: String
    var modelID: String
    var modelName: String
    var architectureRaw: String
    /// Copied out of the request so search works without decoding.
    var prompt: String
    var requestData: Data
    var filePaths: [String]
    var seed: Int64
    var seconds: Double
    var peakMemoryBytes: Int64
    var estimatedMemoryBytes: Int64
    var targetRaw: String
    /// Cloud runs only (Milestone 12), in US cents.
    var cloudCostCents: Int?
    /// Results saved by a workflow's Save node (schema V2): the workflow, its revision when it
    /// ran, the run (`WorkflowRunRecord.id`) and the Save node. Nil for the workspaces.
    var workflowID: UUID?
    var workflowRevision: Int?
    var workflowRunID: UUID?
    var workflowNodeID: UUID?

    init(kind: Kind = .image, model: RunnableModel, request: ImageGenerationRequest, result: ImageGenerationResult,
         estimatedMemoryBytes: UInt64, target: RunTarget = .local, createdAt: Date = .now) {
        self.id = UUID()
        self.createdAt = createdAt
        self.kindRaw = kind.rawValue
        self.modelID = model.id
        self.modelName = model.name
        self.architectureRaw = model.architecture.rawValue
        self.prompt = request.prompt
        var stored = request
        stored.seed = result.seed
        self.requestData = (try? JSONEncoder().encode(stored)) ?? Data()
        self.filePaths = result.images.map(\.path)
        self.seed = Int64(result.seed)
        self.seconds = result.seconds
        self.peakMemoryBytes = Int64(result.peakMemoryBytes)
        self.estimatedMemoryBytes = Int64(estimatedMemoryBytes)
        self.targetRaw = target.rawValue
    }

    /// Music/audio generations.
    init(model: RunnableModel, audio request: AudioGenerationRequest, result: AudioGenerationResult,
         estimatedMemoryBytes: UInt64, target: RunTarget = .local, createdAt: Date = .now) {
        self.id = UUID()
        self.createdAt = createdAt
        self.kindRaw = Kind.audio.rawValue
        self.modelID = model.id
        self.modelName = model.name
        self.architectureRaw = model.architecture.rawValue
        self.prompt = request.prompt
        var stored = request
        stored.seed = result.seed
        self.requestData = (try? JSONEncoder().encode(stored)) ?? Data()
        self.filePaths = result.files.map(\.path)
        self.seed = Int64(result.seed)
        self.seconds = result.seconds
        self.peakMemoryBytes = Int64(result.peakMemoryBytes)
        self.estimatedMemoryBytes = Int64(estimatedMemoryBytes)
        self.targetRaw = target.rawValue
    }

    /// Video generations.
    init(model: RunnableModel, video request: VideoGenerationRequest, result: VideoGenerationResult,
         estimatedMemoryBytes: UInt64, target: RunTarget = .local, createdAt: Date = .now) {
        self.id = UUID()
        self.createdAt = createdAt
        self.kindRaw = Kind.video.rawValue
        self.modelID = model.id
        self.modelName = model.name
        self.architectureRaw = model.architecture.rawValue
        self.prompt = request.prompt
        var stored = request.normalized(for: model.architecture)
        stored.seed = result.seed
        stored.width = result.width
        stored.height = result.height
        stored.frames = result.frames
        stored.fps = result.fps
        self.requestData = (try? JSONEncoder().encode(stored)) ?? Data()
        self.filePaths = result.files.map(\.path)
        self.seed = Int64(result.seed)
        self.seconds = result.seconds
        self.peakMemoryBytes = Int64(result.peakMemoryBytes)
        self.estimatedMemoryBytes = Int64(estimatedMemoryBytes)
        self.targetRaw = target.rawValue
    }

    var kind: Kind { Kind(rawValue: kindRaw) ?? .image }
    var target: RunTarget { RunTarget(rawValue: targetRaw) ?? .local }
    var architecture: ModelArchitecture { ModelArchitecture(rawValue: architectureRaw) ?? .unknown }
    var imageRequest: ImageGenerationRequest? {
        kind == .image ? try? JSONDecoder().decode(ImageGenerationRequest.self, from: requestData) : nil
    }
    var audioRequest: AudioGenerationRequest? {
        kind == .audio ? try? JSONDecoder().decode(AudioGenerationRequest.self, from: requestData) : nil
    }
    var videoRequest: VideoGenerationRequest? {
        kind == .video ? try? JSONDecoder().decode(VideoGenerationRequest.self, from: requestData) : nil
    }
    var files: [URL] { filePaths.map { URL(fileURLWithPath: $0) } }
    var primaryFile: URL? { files.first }
}
