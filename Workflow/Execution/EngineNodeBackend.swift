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
/// screens. Load Model and Apply LoRA return handles to a `ModelSpec`; each generation node
/// becomes one queue job whose result comes back unsaved (Save nodes decide what reaches the
/// Gallery).
@MainActor
final class EngineNodeBackend: NodeExecutionBackend {
    let id = "engine"
    static let handled: Set<NodeTypeID> = WorkflowRequestBuilder.generationTypes.union([BuiltInNodes.loadModel, BuiltInNodes.applyLoRA])

    private let queue: GenerationQueue
    private let resolveModel: (String) -> RunnableModel?
    /// Set for each run by whoever starts it.
    var context: WorkflowRunContext?
    private var specs: [UUID: ModelSpec] = [:]
    private var running: GenerationQueue.Job?
    private var cancelRequested = false

    init(queue: GenerationQueue, resolveModel: @escaping (String) -> RunnableModel?) {
        self.queue = queue
        self.resolveModel = resolveModel
    }

    /// Model specs still held (tests check that a run frees them all).
    var liveSpecCount: Int { specs.count }

    func canExecute(_ definition: NodeDefinition) -> Bool { Self.handled.contains(definition.id) }

    func execute(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        cancelRequested = false
        switch invocation.node.type {
        case BuiltInNodes.loadModel:
            guard let id = invocation.string("model"), !id.isEmpty else { throw NodeExecutionError.message("Choose a model.") }
            guard let model = resolveModel(id), !model.isLoRA else {
                throw NodeExecutionError.message("The chosen model isn\u{2019}t installed any more. Choose another in Load Model.")
            }
            return ["model": .handle(store(ModelSpec(model: model)))]

        case BuiltInNodes.applyLoRA:
            guard let base = spec(invocation.inputs["model"]) else { throw NodeExecutionError.message("Connect a model.") }
            guard let id = invocation.string("lora"), let lora = resolveModel(id), let file = lora.loraFile else {
                throw NodeExecutionError.message("The chosen LoRA isn\u{2019}t installed any more. Choose another in Apply LoRA.")
            }
            var next = base
            next.loras.append(LoRASelection(id: lora.id, name: lora.name, path: file, weight: invocation.number("weight") ?? 1,
                                            sizeBytes: lora.variant.diskBytes))
            return ["model": .handle(store(next))]

        default:
            return try await generate(invocation, progress: progress)
        }
    }

    func release(_ handles: [ValueHandle]) async {
        for handle in handles { specs[handle.object] = nil }
    }

    func cancel() {
        cancelRequested = true
        if let running { queue.cancel(running) }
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
            job.onEvent = { event in
                switch event {
                case .startingEngine: progress(.status("Starting the engine"))
                case .loadingModel: progress(.status("Loading \(modelName)"))
                case .progress(let step, let total, let preview):
                    progress(.step(step, of: total))
                    if let preview { progress(.preview(preview)) }
                case .phase(let phase): progress(.status(phase == "encoding" ? "Encoding the video" : "Decoding"))
                case .status(let text): progress(.status(text))
                case .memory: break
                }
            }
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

    // MARK: Specs

    private func store(_ spec: ModelSpec) -> ValueHandle {
        let handle = ValueHandle(backend: id, type: .model)
        specs[handle.object] = spec
        return handle
    }

    private func spec(_ value: WorkflowValue?) -> ModelSpec? {
        guard let handle = value?.handle, handle.backend == id else { return nil }
        return specs[handle.object]
    }
}
