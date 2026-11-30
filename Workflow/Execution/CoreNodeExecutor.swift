import Foundation

/// Runs the nodes that need no engine: text, numbers, seeds, file inputs, joins and math, and
/// collects the inputs of output nodes. Everything here is instant and has no side effects.
@MainActor
final class CoreNodeExecutor: NodeExecutionBackend {
    let id = "core"
    /// Seeds drawn for Seed nodes left empty, so a run can be repeated exactly.
    var randomSeed: () -> UInt32 = { UInt32.random(in: 0...UInt32.max) }

    static let handled: Set<NodeTypeID> = [
        BuiltInNodes.prompt, BuiltInNodes.number, BuiltInNodes.boolean, BuiltInNodes.seed,
        BuiltInNodes.loadImage, BuiltInNodes.loadVideo, BuiltInNodes.loadAudio,
        BuiltInNodes.joinText, BuiltInNodes.math, BuiltInNodes.previewImage,
    ]

    func canExecute(_ definition: NodeDefinition) -> Bool { Self.handled.contains(definition.id) }

    func execute(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        switch invocation.node.type {
        case BuiltInNodes.prompt:
            return ["text": .string(invocation.string("text") ?? "")]
        case BuiltInNodes.number:
            return ["value": .number(invocation.number("value") ?? 0)]
        case BuiltInNodes.boolean:
            return ["value": .bool(invocation.parameters["value"]?.boolValue ?? false)]
        case BuiltInNodes.seed:
            return ["seed": .number(invocation.number("seed") ?? Double(randomSeed()))]
        case BuiltInNodes.loadImage, BuiltInNodes.loadVideo, BuiltInNodes.loadAudio:
            guard let asset = invocation.parameters["file"]?.assetValue else { throw NodeExecutionError.message("Choose a file.") }
            let url = asset.resolved(relativeTo: invocation.workflowFolder)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw NodeExecutionError.message("\(url.lastPathComponent) can\u{2019}t be found. It may have been moved or renamed.")
            }
            let type = invocation.definition.outputs[0].type
            return [invocation.definition.outputs[0].id: .media([url], type)]
        case BuiltInNodes.joinText:
            guard case .string(let a)? = invocation.inputs["a"], case .string(let b)? = invocation.inputs["b"] else {
                throw NodeExecutionError.message("Join Text needs two texts.")
            }
            let separator = invocation.string("separator") ?? ", "
            return ["text": .string([a, b].filter { !$0.isEmpty }.joined(separator: separator))]
        case BuiltInNodes.math:
            guard case .number(let a)? = invocation.inputs["a"], case .number(let b)? = invocation.inputs["b"] else {
                throw NodeExecutionError.message("Math needs two numbers.")
            }
            switch invocation.string("operation") ?? "add" {
            case "subtract": return ["result": .number(a - b)]
            case "multiply": return ["result": .number(a * b)]
            case "divide":
                guard b != 0 else { throw NodeExecutionError.message("Math can\u{2019}t divide by zero.") }
                return ["result": .number(a / b)]
            default: return ["result": .number(a + b)]
            }
        case BuiltInNodes.previewImage:
            return [:] // the runner records the input as the node's result
        default:
            throw NodeExecutionError.message("The built-in executor can\u{2019}t run \(invocation.definition.displayName).")
        }
    }

    func release(_ handles: [ValueHandle]) async {}
    func cancel() {}
}

nonisolated enum NodeExecutionError: LocalizedError, Equatable {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}
