import Foundation

/// Where each node stands during and after a run.
nonisolated enum NodeRunStatus: Equatable, Sendable {
    case pending, running, succeeded, skipped, cancelled
    case failed(String)
}

nonisolated struct NodeRunRecord: Equatable, Sendable {
    var status: NodeRunStatus = .pending
    var startedAt: Date?
    var finishedAt: Date?
    /// Which backend ran it.
    var backend: String?
}

/// What a finished run produced, with enough detail to repeat it.
nonisolated struct WorkflowRunResult: Equatable, Sendable {
    var runID: UUID
    var workflowID: UUID
    var workflowRevision: Int
    var startedAt: Date
    var finishedAt: Date
    var nodes: [NodeID: NodeRunRecord]
    /// Every value produced, by output port (including drawn seeds).
    var values: [PortRef: WorkflowValue]
    /// For each output node (Save, Preview): the values it received, by input port.
    var outputs: [NodeID: [String: WorkflowValue]]
}

nonisolated enum WorkflowRunError: LocalizedError, Equatable {
    case invalid([ValidationIssue])
    case noBackend(node: NodeID, name: String)
    case nodeFailed(node: NodeID, name: String, message: String)
    case badOutput(node: NodeID, name: String, port: String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalid(let issues): return issues.first?.message ?? "The workflow can\u{2019}t run yet."
        case .noBackend(_, let name): return "No engine available on this Mac can run \(name)."
        case .nodeFailed(_, let name, let message): return "\(name) failed: \(message)"
        case .badOutput(_, let name, let port): return "\(name) finished without producing \(port)."
        case .cancelled: return "The run was cancelled."
        }
    }
}

/// Live run events, for the editor to show per-node state.
nonisolated enum WorkflowRunEvent: Equatable, Sendable {
    case nodeStarted(NodeID)
    case nodeProgress(NodeID, NodeProgress)
    case nodeFinished(NodeID)
    case nodeFailed(NodeID, String)
}

/// Runs a plan step by step: resolves each node's inputs from earlier outputs, picks the backend
/// that can run it, checks what comes back, and frees engine objects as soon as nothing needs them.
/// Cancellation is checked between nodes and forwarded to the running backend; whatever happens,
/// every engine object created during the run is released before `run` returns.
@MainActor
final class WorkflowRunner {
    let registry: NodeRegistry
    private let backends: [NodeExecutionBackend]
    private var current: NodeExecutionBackend?
    private var cancelRequested = false

    /// `backends` are asked in order; the built-in executor is always first.
    init(registry: NodeRegistry = .builtIn, core: CoreNodeExecutor? = nil, backends: [NodeExecutionBackend]) {
        self.registry = registry
        self.backends = [core ?? CoreNodeExecutor()] + backends
    }

    func cancel() {
        cancelRequested = true
        current?.cancel()
    }

    /// Files go to `outputDirectory/<runID>`.
    func run(_ document: WorkflowDocument, plan: ExecutionPlan, outputDirectory: URL, workflowFolder: URL? = nil, runID: UUID = UUID(),
             events: @escaping @MainActor (WorkflowRunEvent) -> Void = { _ in }) async throws -> WorkflowRunResult {
        cancelRequested = false
        let started = Date()
        var records = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.id, NodeRunRecord()) })
        for id in plan.skipped { records[id]?.status = .skipped }
        var values: [PortRef: WorkflowValue] = [:]
        var outputs: [NodeID: [String: WorkflowValue]] = [:]
        var handles = HandleStore()
        let runFolder = outputDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)

        func free(_ list: [ValueHandle]) async {
            for backend in backends {
                let mine = list.filter { $0.backend == backend.id }
                if !mine.isEmpty { await backend.release(mine) }
            }
        }

        func finish(_ error: Error) async -> Error {
            await free(handles.drain())
            let cancelled = error as? WorkflowRunError == .cancelled
            for (id, record) in records {
                switch record.status {
                case .running: records[id]?.status = cancelled ? .cancelled : .failed(error.localizedDescription)
                case .pending where cancelled: records[id]?.status = .cancelled
                default: break
                }
            }
            current = nil
            return error
        }

        for step in plan.steps {
            if cancelRequested || Task.isCancelled { throw await finish(WorkflowRunError.cancelled) }
            guard let node = document.node(step.node), let definition = registry.definition(node.type) else { continue }
            let name = node.title ?? definition.displayName
            guard let backend = backends.first(where: { $0.canExecute(definition) }) else {
                throw await finish(WorkflowRunError.noBackend(node: node.id, name: name))
            }

            var inputs: [String: WorkflowValue] = [:]
            for edge in document.incoming(node.id) {
                if let value = values[edge.from] { inputs[edge.to.port] = value }
            }
            var parameters: [String: ParameterValue] = [:]
            for parameter in definition.parameters {
                if let value = node.parameters[parameter.id] ?? parameter.defaultValue { parameters[parameter.id] = value }
            }
            let invocation = NodeInvocation(runID: runID, node: node, definition: definition, inputs: inputs, parameters: parameters,
                                            outputDirectory: runFolder, workflowFolder: workflowFolder)

            records[node.id]?.status = .running
            records[node.id]?.startedAt = Date()
            records[node.id]?.backend = backend.id
            current = backend
            events(.nodeStarted(node.id))
            let produced: [String: WorkflowValue]
            do {
                produced = try await backend.execute(invocation) { progress in events(.nodeProgress(node.id, progress)) }
            } catch {
                if cancelRequested || error is CancellationError || (error as? GenerationError) == .cancelled {
                    throw await finish(WorkflowRunError.cancelled)
                }
                let message = error.localizedDescription
                events(.nodeFailed(node.id, message))
                records[node.id]?.status = .failed(message)
                records[node.id]?.finishedAt = Date()
                throw await finish(WorkflowRunError.nodeFailed(node: node.id, name: name, message: message))
            }
            current = nil

            // Handles produced before a cancel still belong to the run: track them first so they are freed.
            for output in definition.outputs {
                if let handle = produced[output.id]?.handle,
                   let unused = handles.produced(handle, consumers: plan.consumers[PortRef(node: node.id, port: output.id)] ?? 0) {
                    await free([unused])
                }
            }
            for output in definition.outputs {
                guard let value = produced[output.id], value.portType == output.type else {
                    records[node.id]?.status = .failed("Missing \(output.name)")
                    throw await finish(WorkflowRunError.badOutput(node: node.id, name: name, port: output.name))
                }
                values[PortRef(node: node.id, port: output.id)] = value
            }
            if definition.execution.isOutput { outputs[node.id] = inputs }

            // This step has read its inputs: free engine objects with no reader left.
            var done: [ValueHandle] = []
            for value in inputs.values { if let handle = value.handle, let last = handles.consumed(handle) { done.append(last) } }
            await free(done)

            records[node.id]?.status = .succeeded
            records[node.id]?.finishedAt = Date()
            events(.nodeFinished(node.id))
            if cancelRequested { throw await finish(WorkflowRunError.cancelled) }
        }

        await free(handles.drain())
        return WorkflowRunResult(runID: runID, workflowID: document.id, workflowRevision: document.metadata.revision,
                                 startedAt: started, finishedAt: Date(), nodes: records, values: values, outputs: outputs)
    }
}
