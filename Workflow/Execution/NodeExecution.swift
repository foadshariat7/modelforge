import Foundation

// The boundary between the workflow engine and whatever runs the nodes. The engine never knows
// whether a node runs in Swift, in the PyTorch worker, in a future MLX engine or elsewhere: it
// asks each registered backend whether it can run a node type and passes values across.

/// A reference to an object that lives inside an engine (a loaded model, an encoded prompt, a
/// latent). Handles travel through the graph; the objects themselves never leave the engine.
nonisolated struct ValueHandle: Hashable, Sendable, CustomStringConvertible {
    /// Which backend owns the object (`NodeExecutionBackend.id`).
    var backend: String
    var object: UUID
    var type: PortType

    init(backend: String, object: UUID = UUID(), type: PortType) {
        self.backend = backend
        self.object = object
        self.type = type
    }

    var description: String { "\(type.rawValue)@\(backend)/\(object.uuidString.prefix(8))" }
}

/// A value on a connection during a run.
nonisolated enum WorkflowValue: Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    /// Image, video, audio or plain files on disk.
    case media([URL], PortType)
    case handle(ValueHandle)

    /// The port type this value can travel on.
    var portType: PortType {
        switch self {
        case .string: return .string
        case .number: return .number
        case .bool: return .boolean
        case .media(_, let type): return type
        case .handle(let handle): return handle.type
        }
    }

    var handle: ValueHandle? { if case .handle(let handle) = self { return handle } else { return nil } }
}

/// Everything a backend needs to run one node.
nonisolated struct NodeInvocation: Sendable {
    var runID: UUID
    var node: WorkflowNode
    var definition: NodeDefinition
    /// Connected inputs by port id (optional, unconnected inputs are absent).
    var inputs: [String: WorkflowValue]
    /// Parameter values with defaults applied.
    var parameters: [String: ParameterValue]
    /// Where the node may write files (unique per run).
    var outputDirectory: URL
    /// The workflow file's folder, for resolving relative asset paths.
    var workflowFolder: URL?

    func string(_ id: String) -> String? { parameters[id]?.stringValue }
    func number(_ id: String) -> Double? { parameters[id]?.numberValue }
}

/// Progress a backend reports while a node runs.
nonisolated enum NodeProgress: Equatable, Sendable {
    case status(String)
    case step(Int, of: Int)
    /// A preview image (PNG or JPEG data) of the result so far.
    case preview(Data)
}

/// Something that runs nodes: the built-in Swift executor, the PyTorch worker (Phase 3), an MLX
/// engine, a ComfyUI-compatible bridge (optional, never required), and so on.
@MainActor
protocol NodeExecutionBackend: AnyObject {
    /// Stable identity; also stamped on the handles this backend creates.
    var id: String { get }
    func canExecute(_ definition: NodeDefinition) -> Bool
    /// Runs one node. Must return a value for every output port the definition declares.
    func execute(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue]
    /// Frees engine objects that nothing in the run needs any more.
    func release(_ handles: [ValueHandle]) async
    /// Stops the node that is running, as soon as the engine can.
    func cancel()
}

/// Tracks engine objects created during a run and frees each one when its last reader has run,
/// or all of them when the run ends, fails or is cancelled, so a failed run never leaves a model
/// occupying memory.
nonisolated struct HandleStore: Sendable {
    private var remaining: [ValueHandle: Int] = [:]

    /// The handles still alive.
    var live: [ValueHandle] { Array(remaining.keys) }

    /// Records a new handle read by `consumers` later steps; returns it if nothing will read it
    /// (the caller frees it at once).
    mutating func produced(_ handle: ValueHandle, consumers: Int) -> ValueHandle? {
        guard consumers > 0 else { return handle }
        remaining[handle, default: 0] += consumers
        return nil
    }

    /// A step finished reading `handle`; returns it when no reader is left.
    mutating func consumed(_ handle: ValueHandle) -> ValueHandle? {
        guard let count = remaining[handle] else { return nil }
        if count <= 1 {
            remaining[handle] = nil
            return handle
        }
        remaining[handle] = count - 1
        return nil
    }

    /// Everything still alive (the run is over); the store is emptied.
    mutating func drain() -> [ValueHandle] {
        defer { remaining = [:] }
        return Array(remaining.keys)
    }
}
