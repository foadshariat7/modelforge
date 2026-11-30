import Foundation

/// What the validator knows about an installed model. Built from the Library by the app; tests
/// build it directly. Keeps validation independent of SwiftData and of any backend.
nonisolated struct WorkflowModelInfo: Equatable, Sendable {
    var id: String
    var name: String
    var architecture: ModelArchitecture
    var mediaKind: MediaKind?
    /// The task the model was published for, when known (e.g. image-to-video for Wan I2V).
    var task: ModelTask?
    var isLoRA: Bool
    /// The engine's own verdict for this model on this Mac.
    var support: BackendSupport
}

/// Looks up installed models by id.
nonisolated protocol WorkflowModelCatalog: Sendable {
    func model(id: String) -> WorkflowModelInfo?
}

/// A catalog from a fixed list (tests, previews, a snapshot of the Library).
nonisolated struct StaticModelCatalog: WorkflowModelCatalog {
    var models: [WorkflowModelInfo]
    func model(id: String) -> WorkflowModelInfo? { models.first { $0.id == id } }
}

/// One problem, tied to the node, port or connection it concerns, in words a person can act on.
nonisolated struct ValidationIssue: Equatable, Sendable, CustomStringConvertible {
    enum Severity: String, Sendable { case error, warning }

    enum Code: String, Sendable {
        case duplicateNode, unknownNodeType, newerNodeVersion
        case danglingConnection, unknownPort, wrongDirection, typeMismatch, inputConnectedTwice
        case missingInput, missingParameter, invalidParameter
        case cycle, noOutput
        case modelNotInstalled, modelUnsupported, wrongModelKind, wrongModelTask, loraMismatch
        case loraNotSupported, extraImagesIgnored
    }

    var severity: Severity
    var code: Code
    var message: String
    var node: NodeID?
    var port: String?
    var edge: UUID?

    var description: String { "\(severity.rawValue): \(message)" }
}

nonisolated struct ValidationReport: Equatable, Sendable {
    var issues: [ValidationIssue]
    var errors: [ValidationIssue] { issues.filter { $0.severity == .error } }
    var warnings: [ValidationIssue] { issues.filter { $0.severity == .warning } }
    /// No errors: the workflow can be planned and run.
    var canRun: Bool { errors.isEmpty }
    func issues(for node: NodeID) -> [ValidationIssue] { issues.filter { $0.node == node } }
}

/// Checks a workflow before it runs: structure, types, parameters, cycles and model compatibility.
/// Pure and deterministic; it never loads a model or touches the engine.
nonisolated struct WorkflowValidator: Sendable {
    var registry: NodeRegistry
    var catalog: (any WorkflowModelCatalog)?

    init(registry: NodeRegistry = .builtIn, catalog: (any WorkflowModelCatalog)? = nil) {
        self.registry = registry
        self.catalog = catalog
    }

    func validate(_ document: WorkflowDocument) -> ValidationReport {
        var issues: [ValidationIssue] = []
        var seen = Set<NodeID>()
        for node in document.nodes where !seen.insert(node.id).inserted {
            issues.append(.init(severity: .error, code: .duplicateNode, message: "Two nodes share the same identity. Duplicate one of them again.", node: node.id))
        }

        for node in document.nodes {
            guard let definition = registry.definition(node.type) else {
                issues.append(.init(severity: .error, code: .unknownNodeType,
                                    message: "\u{201C}\(node.type)\u{201D} isn\u{2019}t a node this version of ModelForge knows. It may come from a newer version or a plugin that isn\u{2019}t installed.",
                                    node: node.id))
                continue
            }
            if node.typeVersion > definition.version {
                issues.append(.init(severity: .error, code: .newerNodeVersion,
                                    message: "\(name(node, definition)) was made with a newer version of ModelForge.", node: node.id))
            }
            issues += parameterIssues(node, definition)
        }

        issues += connectionIssues(document)
        issues += missingInputIssues(document)
        if let cycle = Self.findCycle(document) {
            let names = cycle.compactMap { id in document.node(id).map { name($0, registry.definition($0.type)) } }
            issues.append(.init(severity: .error, code: .cycle,
                                message: "These nodes feed each other in a loop: \(names.joined(separator: " \u{2192} ")). Remove one connection.",
                                node: cycle.first))
        }
        let hasOutput = document.nodes.contains { registry.definition($0.type)?.execution.isOutput == true }
        if !document.nodes.isEmpty && !hasOutput {
            issues.append(.init(severity: .warning, code: .noOutput,
                                message: "Nothing is saved or previewed. Add a Save or Preview node to keep the result."))
        }
        issues += engineLimitIssues(document)
        if catalog != nil { issues += modelIssues(document) }
        // Several generation nodes can share one model chain; report each problem once.
        var unique: [ValidationIssue] = []
        for issue in issues where !unique.contains(issue) { unique.append(issue) }
        return ValidationReport(issues: unique)
    }

    // MARK: Parameters

    private func parameterIssues(_ node: WorkflowNode, _ definition: NodeDefinition) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        let title = name(node, definition)
        for parameter in definition.parameters {
            guard let value = node.parameters[parameter.id] ?? parameter.defaultValue else {
                if parameter.isRequired {
                    issues.append(.init(severity: .error, code: .missingParameter,
                                        message: "\(title): choose a value for \(parameter.name).", node: node.id, port: parameter.id))
                }
                continue
            }
            if let problem = Self.problem(with: value, for: parameter) {
                issues.append(.init(severity: .error, code: .invalidParameter, message: "\(title): \(problem)", node: node.id, port: parameter.id))
            }
        }
        return issues
    }

    static func problem(with value: ParameterValue, for parameter: ParameterDefinition) -> String? {
        switch parameter.kind {
        case .text:
            return value.stringValue == nil ? "\(parameter.name) must be text." : nil
        case .choice(let options):
            guard let text = value.stringValue else { return "\(parameter.name) must be one of \(options.joined(separator: ", "))." }
            return options.contains(text) ? nil : "\(parameter.name) must be one of \(options.joined(separator: ", "))."
        case .toggle:
            return value.boolValue == nil ? "\(parameter.name) must be on or off." : nil
        case .number(let min, let max, _, let integer):
            guard let number = value.numberValue, number.isFinite else { return "\(parameter.name) must be a number." }
            if integer && number.rounded() != number { return "\(parameter.name) must be a whole number." }
            if let min, number < min { return "\(parameter.name) must be at least \(format(min))." }
            if let max, number > max { return "\(parameter.name) must be at most \(format(max))." }
            return nil
        case .seed:
            guard let number = value.numberValue, number.rounded() == number, number >= 0, number <= Double(UInt32.max) else {
                return "the seed must be a whole number from 0 to 4,294,967,295."
            }
            return nil
        case .asset:
            return value.assetValue == nil ? "choose a file for \(parameter.name)." : nil
        case .model:
            guard let id = value.stringValue, !id.isEmpty else { return "choose a model for \(parameter.name)." }
            return nil
        }
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    // MARK: Connections

    private func connectionIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        var connectedInputs = Set<PortRef>()
        for edge in document.edges {
            guard let source = document.node(edge.from.node), let target = document.node(edge.to.node) else {
                issues.append(.init(severity: .error, code: .danglingConnection,
                                    message: "A connection points to a node that no longer exists. Delete the connection.", edge: edge.id))
                continue
            }
            guard let sourceDefinition = registry.definition(source.type), let targetDefinition = registry.definition(target.type) else {
                continue // already reported as unknown node types
            }
            guard let output = sourceDefinition.output(edge.from.port) else {
                let wrongWay = sourceDefinition.input(edge.from.port) != nil
                issues.append(.init(severity: .error, code: wrongWay ? .wrongDirection : .unknownPort,
                                    message: wrongWay
                                        ? "A connection starts at an input of \(name(source, sourceDefinition)). Connections run from outputs to inputs."
                                        : "\(name(source, sourceDefinition)) has no output \u{201C}\(edge.from.port)\u{201D}.",
                                    node: source.id, port: edge.from.port, edge: edge.id))
                continue
            }
            guard let input = targetDefinition.input(edge.to.port) else {
                let wrongWay = targetDefinition.output(edge.to.port) != nil
                issues.append(.init(severity: .error, code: wrongWay ? .wrongDirection : .unknownPort,
                                    message: wrongWay
                                        ? "A connection ends at an output of \(name(target, targetDefinition)). Connections run from outputs to inputs."
                                        : "\(name(target, targetDefinition)) has no input \u{201C}\(edge.to.port)\u{201D}.",
                                    node: target.id, port: edge.to.port, edge: edge.id))
                continue
            }
            if !output.type.canConnect(to: input.type) {
                issues.append(.init(severity: .error, code: .typeMismatch,
                                    message: "\(name(target, targetDefinition)) expects \(input.type.title) for \(input.name), but \(name(source, sourceDefinition)) gives \(output.type.title).",
                                    node: target.id, port: input.id, edge: edge.id))
            }
            if !connectedInputs.insert(edge.to).inserted {
                issues.append(.init(severity: .error, code: .inputConnectedTwice,
                                    message: "\(input.name) on \(name(target, targetDefinition)) has more than one connection. Keep one.",
                                    node: target.id, port: input.id, edge: edge.id))
            }
        }
        return issues
    }

    private func missingInputIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        let connected = Set(document.edges.map(\.to))
        var issues: [ValidationIssue] = []
        for node in document.nodes {
            guard let definition = registry.definition(node.type) else { continue }
            for input in definition.inputs where !input.isOptional && !connected.contains(PortRef(node: node.id, port: input.id)) {
                issues.append(.init(severity: .error, code: .missingInput,
                                    message: "\(name(node, definition)) needs \(input.type.title) connected to \(input.name).",
                                    node: node.id, port: input.id))
            }
        }
        return issues
    }

    /// The nodes of one cycle, in order, or nil when the graph has none.
    static func findCycle(_ document: WorkflowDocument) -> [NodeID]? {
        var successors: [NodeID: [NodeID]] = [:]
        for edge in document.edges { successors[edge.from.node, default: []].append(edge.to.node) }
        enum Mark { case visiting, done }
        var marks: [NodeID: Mark] = [:]
        var stack: [NodeID] = []

        func visit(_ id: NodeID) -> [NodeID]? {
            if marks[id] == .done { return nil }
            if marks[id] == .visiting {
                let start = stack.firstIndex(of: id) ?? 0
                return Array(stack[start...])
            }
            marks[id] = .visiting
            stack.append(id)
            for next in successors[id] ?? [] {
                if let cycle = visit(next) { return cycle }
            }
            stack.removeLast()
            marks[id] = .done
            return nil
        }

        for node in document.nodes {
            if let cycle = visit(node.id) { return cycle }
        }
        return nil
    }

    // MARK: Models

    /// Follows a node's model input upstream through LoRA nodes to the Load Model node.
    static func modelSource(for node: NodeID, in document: WorkflowDocument, registry: NodeRegistry) -> (loader: WorkflowNode, loras: [WorkflowNode])? {
        var loras: [WorkflowNode] = []
        var current = node
        var visited = Set<NodeID>()
        while visited.insert(current).inserted {
            guard let edge = document.incoming(current).first(where: { $0.to.port == "model" }),
                  let upstream = document.node(edge.from.node) else { return nil }
            if upstream.type == BuiltInNodes.loadModel { return (upstream, loras) }
            if upstream.type == BuiltInNodes.applyLoRA {
                loras.append(upstream)
                current = upstream.id
                continue
            }
            return nil
        }
        return nil
    }

    private func modelIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        guard let catalog else { return [] }
        var issues: [ValidationIssue] = []

        for node in document.nodes where node.type == BuiltInNodes.loadModel {
            guard let id = node.parameters["model"]?.stringValue, !id.isEmpty else { continue }
            guard let model = catalog.model(id: id) else {
                issues.append(.init(severity: .error, code: .modelNotInstalled,
                                    message: "The model \u{201C}\(id)\u{201D} isn\u{2019}t in your Library. Download it in Discover or choose another.",
                                    node: node.id, port: "model"))
                continue
            }
            if model.isLoRA {
                issues.append(.init(severity: .error, code: .wrongModelKind,
                                    message: "\(model.name) is a LoRA. Load a base model here and add the LoRA with Apply LoRA.", node: node.id, port: "model"))
            } else if case .unsupported(let reason) = model.support {
                issues.append(.init(severity: .error, code: .modelUnsupported, message: "\(model.name): \(reason)", node: node.id, port: "model"))
            }
        }

        for node in document.nodes {
            guard let definition = registry.definition(node.type), definition.requiredMedia != nil || definition.requiredTask != nil,
                  let source = Self.modelSource(for: node.id, in: document, registry: registry),
                  let modelID = source.loader.parameters["model"]?.stringValue,
                  let model = catalog.model(id: modelID), !model.isLoRA else { continue }
            let title = name(node, definition)
            if let media = definition.requiredMedia, let kind = model.mediaKind, kind != media {
                issues.append(.init(severity: .error, code: .wrongModelKind,
                                    message: "\(title) needs \(article(media)) \(media.rawValue) model, but \(model.name) makes \(kind.rawValue).",
                                    node: node.id, port: "model"))
            } else if let task = definition.requiredTask, let modelTask = model.task, modelTask.mediaKind == task.mediaKind, modelTask != task {
                issues.append(.init(severity: .error, code: .wrongModelTask,
                                    message: "\(model.name) is a \(modelTask.title.lowercased()) model; use it with the \(modelTask.title) node instead of \(title).",
                                    node: node.id, port: "model"))
            }
            for lora in source.loras {
                guard let loraID = lora.parameters["lora"]?.stringValue, !loraID.isEmpty else { continue }
                guard let info = catalog.model(id: loraID) else {
                    issues.append(.init(severity: .error, code: .modelNotInstalled,
                                        message: "The LoRA \u{201C}\(loraID)\u{201D} isn\u{2019}t in your Library.", node: lora.id, port: "lora"))
                    continue
                }
                if !info.isLoRA {
                    issues.append(.init(severity: .error, code: .wrongModelKind,
                                        message: "\(info.name) isn\u{2019}t a LoRA. Choose a LoRA here.", node: lora.id, port: "lora"))
                } else if info.architecture != .unknown, model.architecture != .unknown, info.architecture != model.architecture {
                    issues.append(.init(severity: .error, code: .loraMismatch,
                                        message: "\(info.name) is made for \(info.architecture.title), but the model is \(model.architecture.title).",
                                        node: lora.id, port: "lora"))
                }
            }
        }
        return issues
    }

    /// What the engine can't do yet, independent of which models are installed.
    private func engineLimitIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        for node in document.nodes {
            guard let definition = registry.definition(node.type) else { continue }
            let title = name(node, definition)
            // The engine applies LoRAs to image models only.
            if let media = definition.requiredMedia, media != .image,
               let source = Self.modelSource(for: node.id, in: document, registry: registry), let lora = source.loras.first {
                issues.append(.init(severity: .error, code: .loraNotSupported,
                                    message: "LoRAs work with image models only for now. Remove Apply LoRA before \(title).",
                                    node: lora.id, port: "model"))
            }
            // Several pictures into a single start image: only the first is used.
            for edge in document.incoming(node.id) {
                guard let port = definition.inputs.first(where: { $0.id == edge.to.port }), port.type == .image,
                      let upstream = document.node(edge.from.node), upstream.type == BuiltInNodes.textToImage,
                      let upstreamDefinition = registry.definition(upstream.type) else { continue }
                let count = upstream.parameters["count"]?.numberValue
                    ?? upstreamDefinition.parameters.first { $0.id == "count" }?.defaultValue?.numberValue ?? 1
                if count > 1, !definition.execution.isOutput {
                    issues.append(.init(severity: .warning, code: .extraImagesIgnored,
                                        message: "\(name(upstream, upstreamDefinition)) makes \(Int(count)) pictures, but \(title) uses only the first.",
                                        node: node.id, port: port.id))
                }
            }
        }
        return issues
    }

    private func article(_ media: MediaKind) -> String { media == .image || media == .audio ? "an" : "a" }

    private func name(_ node: WorkflowNode, _ definition: NodeDefinition?) -> String {
        node.title ?? definition?.displayName ?? node.type.rawValue
    }
}
