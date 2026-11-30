import Foundation

/// Shared by the engine adapter and the output executor during one run: the workflow being run,
/// the unsaved results of generation nodes (so Save can add them to the Gallery with their
/// settings), the seeds the engine used and what was saved.
@MainActor
final class WorkflowRunContext {
    let workflowID: UUID
    let workflowName: String
    let workflowRevision: Int
    /// `WorkflowRunRecord.id`, also the runner's run id (and the run folder's name).
    let recordID: UUID
    /// The unsaved record that produced each generated file.
    private(set) var records: [URL: GenerationRecord] = [:]
    /// The seed the engine used, by generation node.
    var seeds: [NodeID: UInt32] = [:]
    /// Files each generation node produced.
    var producedFiles: [NodeID: [URL]] = [:]
    /// Gallery records saved, by Save node.
    var saved: [NodeID: [UUID]] = [:]

    init(workflowID: UUID, workflowName: String, workflowRevision: Int, recordID: UUID = UUID()) {
        self.workflowID = workflowID
        self.workflowName = workflowName
        self.workflowRevision = workflowRevision
        self.recordID = recordID
    }

    func produced(_ record: GenerationRecord) {
        for file in record.files { records[file.standardizedFileURL] = record }
    }

    func record(for file: URL) -> GenerationRecord? { records[file.standardizedFileURL] }

    var savedRecordIDs: [UUID] { saved.values.flatMap { $0 } }
}

/// Runs model and generation nodes on the app's engine, through the shared `GenerationQueue`:
/// the same path, memory owner, training lock and calibration as the Image, Video and Audio
/// screens. Load Model and Apply LoRA return handles to a `ModelSpec`; each coarse generation
/// node becomes one queue job whose result comes back unsaved (Save nodes decide what reaches the
/// Gallery).
///
/// Fine-grained image nodes (Phase 5, `ImageNodes`) run on the engine's object store instead: the
/// first one makes the run hold the engine (`GenerationQueue.acquireEngine`), encoded prompts and
/// latents stay in the worker as run objects, and the run lets go of the engine when it ends.
@MainActor
final class EngineNodeBackend: NodeExecutionBackend {
    let id = "engine"
    static let handled: Set<NodeTypeID> = WorkflowRequestBuilder.generationTypes
        .union([BuiltInNodes.loadModel, BuiltInNodes.applyLoRA]).union(ImageNodes.engineTypes)

    /// What a handle refers to.
    enum Object {
        case model(ModelSpec)
        case textEncoder(ModelSpec)
        case vae(VAESource)
        case conditioning(worker: String, family: ModelArchitecture, text: String, control: ControlSelection?)
        case latent(LatentRef)
    }

    enum VAESource: Equatable {
        /// The model's own VAE.
        case model(ModelSpec)
        case standalone(VAESelection, RunnableModel)
    }

    /// A latent: either a size waiting for Sample, or a result in the engine.
    struct LatentRef {
        var worker: String?
        var width: Int
        var height: Int
        var count: Int
        var family: ModelArchitecture?
        /// What made it, for the picture's settings when it is decoded.
        var model: RunnableModel?
        var request: ImageGenerationRequest?
    }

    let queue: GenerationQueue
    let resolveModel: (String) -> RunnableModel?
    /// The engine for fine-grained nodes (the app's PyTorch backend; tests script one).
    var imageEngine: (any ImageNodeEngine)?
    /// Set for each run by whoever starts it.
    var context: WorkflowRunContext?
    private var objects: [UUID: Object] = [:]
    /// How many live graph values refer to each engine object.
    private var workerReferences: [String: Int] = [:]
    private var running: GenerationQueue.Job?
    var cancelRequested = false
    /// The run holding the engine for its fine-grained nodes.
    var holding: UUID?
    var waitingForEngine: UUID?

    init(queue: GenerationQueue, resolveModel: @escaping (String) -> RunnableModel?) {
        self.queue = queue
        self.resolveModel = resolveModel
    }

    /// Objects still held (tests check that a run frees them all).
    var liveSpecCount: Int { objects.count }
    /// Whether this run holds the engine now (tests).
    var isHoldingEngine: Bool { holding != nil }

    func canExecute(_ definition: NodeDefinition) -> Bool { Self.handled.contains(definition.id) }

    func execute(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        cancelRequested = false
        switch invocation.node.type {
        case BuiltInNodes.loadModel:
            guard let id = invocation.string("model"), !id.isEmpty else { throw NodeExecutionError.message("Choose a model.") }
            guard let model = resolveModel(id), !model.isLoRA else {
                throw NodeExecutionError.message("The chosen model isn\u{2019}t installed any more. Choose another in Load Model.")
            }
            let spec = ModelSpec(model: model)
            return ["model": .handle(store(.model(spec), .model)),
                    "textEncoder": .handle(store(.textEncoder(spec), .textEncoder)),
                    "vae": .handle(store(.vae(.model(spec)), .vae))]

        case BuiltInNodes.applyLoRA:
            guard let base = spec(invocation.inputs["model"]) else { throw NodeExecutionError.message("Connect a model.") }
            guard let id = invocation.string("lora"), let lora = resolveModel(id), let file = lora.loraFile else {
                throw NodeExecutionError.message("The chosen LoRA isn\u{2019}t installed any more. Choose another in Apply LoRA.")
            }
            var next = base
            next.loras.append(LoRASelection(id: lora.id, name: lora.name, path: file, weight: invocation.number("weight") ?? 1,
                                            sizeBytes: lora.variant.diskBytes))
            return ["model": .handle(store(.model(next), .model))]

        case let type where ImageNodes.engineTypes.contains(type):
            return try await executeImageNode(invocation, progress: progress)

        default:
            return try await generate(invocation, progress: progress)
        }
    }

    func release(_ handles: [ValueHandle]) async {
        var workerHandles: [String] = []
        for handle in handles {
            guard let object = objects.removeValue(forKey: handle.object), let worker = Self.worker(of: object) else { continue }
            // Several graph values can share one engine object (Apply ControlNet keeps the
            // encoded prompt): it is freed when the last of them is.
            let count = (workerReferences[worker] ?? 1) - 1
            if count <= 0 {
                workerReferences[worker] = nil
                workerHandles.append(worker)
            } else {
                workerReferences[worker] = count
            }
        }
        if !workerHandles.isEmpty { await imageEngine?.releaseObjects(workerHandles) }
    }

    func cancel() {
        cancelRequested = true
        if let running { queue.cancel(running) }
        if let waitingForEngine { queue.releaseEngine(runID: waitingForEngine) }
        if holding != nil { imageEngine?.cancel() }
    }

    /// Called when a run ends (finished, failed or stopped): frees what the engine still holds
    /// for it and lets go of the engine.
    func endRun(_ runID: UUID) async {
        objects = [:]
        workerReferences = [:]
        guard holding == runID || waitingForEngine == runID else { return }
        if holding == runID { await imageEngine?.endRun(runID) }
        queue.releaseEngine(runID: runID)
        holding = nil
        waitingForEngine = nil
    }

    // MARK: Generation

    private func generate(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        guard let spec = spec(invocation.inputs["model"]) else { throw NodeExecutionError.message("Connect a model.") }
        guard let output = invocation.definition.outputs.first else { throw WorkflowRequestBuilder.BuildError.unknownNode(invocation.definition.displayName) }
        let payload = try WorkflowRequestBuilder.payload(type: invocation.node.type, explicit: invocation.node.parameters,
                                                         parameters: invocation.parameters, inputs: invocation.inputs, spec: spec)
        let folder = invocation.outputDirectory.appendingPathComponent(invocation.node.id.rawValue.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let origin = GenerationQueue.Origin.workflow(name: context?.workflowName ?? "Workflow", runID: invocation.runID, node: invocation.node.id)
        let modelName = spec.model.name

        let job: GenerationQueue.Job = await withCheckedContinuation { continuation in
            let job = queue.enqueue(payload, model: spec.model, estimatedBytes: WorkflowRequestBuilder.estimatedBytes(payload, spec: spec),
                                    origin: origin, destination: .caller, outputDirectory: folder) { finished in
                continuation.resume(returning: finished)
            }
            job.onEvent = Self.progressMapper(progress, modelName: modelName)
            if job.state == .queued, queue.current != nil { progress(.status("Waiting for the current generation to finish")) }
            running = job
            if cancelRequested { queue.cancel(job) }
        }
        running = nil
        defer { queue.forget(job) }

        switch job.state {
        case .completed:
            guard let record = job.result else { throw NodeExecutionError.message("The engine finished without a result.") }
            context?.produced(record)
            context?.producedFiles[invocation.node.id] = record.files
            context?.seeds[invocation.node.id] = UInt32(clamping: record.seed)
            return [output.id: .media(record.files, output.type)]
        case .cancelled:
            throw GenerationError.cancelled
        default:
            throw job.failure ?? GenerationError.failed("The generation didn\u{2019}t finish.")
        }
    }

    static func progressMapper(_ progress: @escaping @MainActor (NodeProgress) -> Void, modelName: String?) -> (GenerationEvent) -> Void {
        { event in
            switch event {
            case .startingEngine: progress(.status("Starting the engine"))
            case .loadingModel: progress(.status("Loading \(modelName ?? "the model")"))
            case .progress(let step, let total, let preview):
                progress(.step(step, of: total))
                if let preview { progress(.preview(preview)) }
            case .phase(let phase): progress(.status(phase == "encoding" ? "Encoding the video" : "Decoding"))
            case .status(let text): progress(.status(text))
            case .memory: break
            }
        }
    }

    // MARK: Objects

    func store(_ object: Object, _ type: PortType) -> ValueHandle {
        let handle = ValueHandle(backend: id, type: type)
        objects[handle.object] = object
        if let worker = Self.worker(of: object) { workerReferences[worker, default: 0] += 1 }
        return handle
    }

    private static func worker(of object: Object) -> String? {
        switch object {
        case .conditioning(let worker, _, _, _): return worker
        case .latent(let latent): return latent.worker
        default: return nil
        }
    }

    func store(latent: LatentRef) -> ValueHandle { store(.latent(latent), .latent) }

    func object(_ value: WorkflowValue?) -> Object? {
        guard let handle = value?.handle, handle.backend == id else { return nil }
        return objects[handle.object]
    }

    private func spec(_ value: WorkflowValue?) -> ModelSpec? {
        if case .model(let spec)? = object(value) { return spec }
        return nil
    }
}
