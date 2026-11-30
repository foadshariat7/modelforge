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
    /// What the file is (Phase 4): VAEs, text encoders and the like can't be loaded as a model.
    var category: ModelCategory = .checkpoint
    /// Everything the model can do, when known (a TI2V model: text and image to video).
    var tasks: [ModelTask] = []
    /// The engine's verdict per task, where it differs from `support`.
    var taskSupport: [ModelTask: BackendSupport] = [:]
    /// Add-ons (VAEs, embeddings): the family they were made for, when known.
    var baseArchitecture: ModelArchitecture?
    /// Video models: the variant, whose rules decide LoRAs and video to video (Phase 6).
    var videoVariant: VideoVariant?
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
        /// Fine-grained image nodes (Phase 5).
        case fineNodesUnsupported, familyMismatch, latentNotSampled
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
        issues += latentIssues(document)
        if catalog != nil { issues += modelIssues(document) + fineNodeIssues(document) }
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
        case .component(let category):
            guard let id = value.stringValue, !id.isEmpty else { return "choose \(category.phrase) for \(parameter.name)." }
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

    /// The Load Model node behind an input, following Apply LoRA (model) and Load Embedding
    /// (text encoder) chains. Nil when the input isn't connected to one.
    static func loader(feeding node: NodeID, port: String, in document: WorkflowDocument) -> WorkflowNode? {
        var current = node
        var port = port
        var visited = Set<NodeID>()
        while visited.insert(current).inserted {
            guard let edge = document.incoming(current).first(where: { $0.to.port == port }),
                  let upstream = document.node(edge.from.node) else { return nil }
            switch upstream.type {
            case BuiltInNodes.loadModel: return upstream
            case BuiltInNodes.applyLoRA: current = upstream.id; port = "model"
            case ImageNodes.loadEmbedding: current = upstream.id; port = "textEncoder"
            default: return nil
            }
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
            } else if !model.category.isBaseModel {
                issues.append(.init(severity: .error, code: .wrongModelKind,
                                    message: "\(model.name) is \(model.category.phrase), not a model. Choose a model here.", node: node.id, port: "model"))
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
            } else if let task = definition.requiredTask, !model.tasks.isEmpty, !model.tasks.contains(task),
                      model.tasks.contains(where: { $0.mediaKind == task.mediaKind }) {
                let can = model.tasks.map(\.title).joined(separator: " and ")
                issues.append(.init(severity: .error, code: .wrongModelTask,
                                    message: "\(model.name) is a \(can.lowercased()) model; use it with the \(model.tasks[0].title) node instead of \(title).",
                                    node: node.id, port: "model"))
            } else if let task = definition.requiredTask, model.tasks.isEmpty, let modelTask = model.task, modelTask.mediaKind == task.mediaKind, modelTask != task {
                issues.append(.init(severity: .error, code: .wrongModelTask,
                                    message: "\(model.name) is a \(modelTask.title.lowercased()) model; use it with the \(modelTask.title) node instead of \(title).",
                                    node: node.id, port: "model"))
            } else if let task = definition.requiredTask, case .unsupported(let reason)? = model.taskSupport[task] {
                issues.append(.init(severity: .error, code: .modelUnsupported, message: reason, node: node.id, port: "model"))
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

    // MARK: Fine-grained image nodes (Phase 5)

    /// Where a latent comes from, following Upscale Latent back to Sample, Encode Image or Empty Latent.
    private func latentOrigin(of node: NodeID, port: String = "latent", in document: WorkflowDocument) -> WorkflowNode? {
        var current = node
        var visited = Set<NodeID>()
        while visited.insert(current).inserted {
            guard let edge = document.incoming(current).first(where: { $0.to.port == (current == node ? port : "latent") }),
                  let upstream = document.node(edge.from.node) else { return nil }
            if upstream.type == ImageNodes.upscaleLatent { current = upstream.id; continue }
            return upstream
        }
        return nil
    }

    /// Decode needs a latent that went through Sample (or Encode Image).
    private func latentIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        document.nodes.filter { $0.type == ImageNodes.decode }.compactMap { node in
            guard latentOrigin(of: node.id, in: document)?.type == ImageNodes.emptyLatent else { return nil }
            return .init(severity: .error, code: .latentNotSampled,
                         message: "\(name(node, registry.definition(node.type))): this latent is still empty noise. Connect it through Sample first.",
                         node: node.id, port: "latent")
        }
    }

    /// The family of the model loaded by a Load Model node.
    private func family(of loader: WorkflowNode?) -> ModelArchitecture? {
        guard let id = loader?.parameters["model"]?.stringValue, let model = catalog?.model(id: id), !model.isLoRA else { return nil }
        return model.architecture
    }

    /// The family a VAE input decodes for: its Load Model's family, or a Load VAE file's family.
    private func vaeFamily(feeding node: NodeID, in document: WorkflowDocument) -> (family: ModelArchitecture, name: String)? {
        guard let edge = document.incoming(node).first(where: { $0.to.port == "vae" }), let upstream = document.node(edge.from.node) else { return nil }
        if upstream.type == BuiltInNodes.loadModel, let family = family(of: upstream) {
            return (family, catalog?.model(id: upstream.parameters["model"]?.stringValue ?? "")?.name ?? "the model")
        }
        if upstream.type == ImageNodes.loadVAE, let id = upstream.parameters["vae"]?.stringValue, let info = catalog?.model(id: id),
           let base = info.baseArchitecture, base != .unknown {
            return (base, info.name)
        }
        return nil
    }

    /// The family of a latent: the model that sampled it, or the VAE that encoded it.
    private func latentFamily(of node: NodeID, in document: WorkflowDocument) -> ModelArchitecture? {
        guard let origin = latentOrigin(of: node, in: document) else { return nil }
        switch origin.type {
        case ImageNodes.sample: return family(of: Self.modelSource(for: origin.id, in: document, registry: registry)?.loader)
        case ImageNodes.encodeImage: return vaeFamily(feeding: origin.id, in: document)?.family
        default: return nil
        }
    }

    /// The Encode Prompt node behind a conditioning input (through Apply ControlNet).
    private func promptEncoder(feeding node: NodeID, port: String, in document: WorkflowDocument) -> WorkflowNode? {
        var current = node
        var port = port
        var visited = Set<NodeID>()
        while visited.insert(current).inserted {
            guard let edge = document.incoming(current).first(where: { $0.to.port == port }), let upstream = document.node(edge.from.node) else { return nil }
            if upstream.type == ImageNodes.encodePrompt { return upstream }
            guard upstream.type == ImageNodes.applyControlNet else { return nil }
            current = upstream.id
            port = "conditioning"
        }
        return nil
    }

    private func fineNodeIssues(_ document: WorkflowDocument) -> [ValidationIssue] {
        guard let catalog else { return [] }
        var issues: [ValidationIssue] = []
        for node in document.nodes {
            let title = name(node, registry.definition(node.type))
            switch node.type {
            case ImageNodes.loadVAE, ImageNodes.loadEmbedding:
                let port = node.type == ImageNodes.loadVAE ? "vae" : "embedding"
                let wanted: ModelCategory = node.type == ImageNodes.loadVAE ? .vae : .embedding
                guard let id = node.parameters[port]?.stringValue, !id.isEmpty else { continue }
                guard let info = catalog.model(id: id) else {
                    issues.append(.init(severity: .error, code: .modelNotInstalled,
                                        message: "\u{201C}\(id)\u{201D} isn\u{2019}t in your Library. Choose another in \(title).", node: node.id, port: port))
                    continue
                }
                if info.category != wanted {
                    issues.append(.init(severity: .error, code: .wrongModelKind,
                                        message: "\(info.name) is \(info.category.phrase), not \(wanted.phrase).", node: node.id, port: port))
                } else if wanted == .embedding,
                          let model = family(of: Self.loader(feeding: node.id, port: "textEncoder", in: document)),
                          let problem = ModelCompatibility.embeddingCheck(name: info.name, base: info.baseArchitecture, model: model) {
                    issues.append(.init(severity: .error, code: .familyMismatch, message: "\(title): \(problem)", node: node.id, port: port))
                }

            case ImageNodes.sample:
                guard let model = family(of: Self.modelSource(for: node.id, in: document, registry: registry)?.loader) else { continue }
                if !ImageFamilies.adapter(for: model).supportsFineNodes {
                    let families = ImageFamilies.fineNodeFamilies.map(\.title).joined(separator: ", ")
                    issues.append(.init(severity: .error, code: .fineNodesUnsupported,
                                        message: "\(title): fine-grained nodes support \(families) models so far, not \(model.title). Use Text to Image for this model.",
                                        node: node.id, port: "model"))
                    continue
                }
                for port in ["positive", "negative"] {
                    guard let encoder = promptEncoder(feeding: node.id, port: port, in: document),
                          let encoded = family(of: Self.loader(feeding: encoder.id, port: "textEncoder", in: document)),
                          encoded != model else { continue }
                    issues.append(.init(severity: .error, code: .familyMismatch,
                                        message: "\(name(encoder, registry.definition(encoder.type))) uses the \(encoded.title) text encoder, but \(title)\u{2019}s model is \(model.title). Encode the prompt with the same model.",
                                        node: node.id, port: port))
                }
                if let edge = document.incoming(node.id).first(where: { $0.to.port == "positive" }),
                   document.node(edge.from.node)?.type == ImageNodes.applyControlNet,
                   let origin = latentOrigin(of: node.id, in: document), origin.type != ImageNodes.emptyLatent {
                    issues.append(.init(severity: .error, code: .familyMismatch,
                                        message: "\(title): a ControlNet guides Sample from an Empty Latent only so far, not when refining a latent.",
                                        node: node.id, port: "latent"))
                }
                if let latent = latentFamily(of: node.id, in: document), !ModelCompatibility.latentFits(latent: latent, vae: model) {
                    issues.append(.init(severity: .error, code: .familyMismatch,
                                        message: "\(title): this latent was made by a \(latent.title) model, which \(model.title) can\u{2019}t refine.",
                                        node: node.id, port: "latent"))
                }

            case ImageNodes.applyControlNet:
                guard let id = node.parameters["controlnet"]?.stringValue, !id.isEmpty else { continue }
                guard let info = catalog.model(id: id) else {
                    issues.append(.init(severity: .error, code: .modelNotInstalled,
                                        message: "\u{201C}\(id)\u{201D} isn\u{2019}t in your Library. Choose another in \(title).", node: node.id, port: "controlnet"))
                    continue
                }
                if info.category != .controlNet {
                    issues.append(.init(severity: .error, code: .wrongModelKind,
                                        message: "\(info.name) is \(info.category.phrase), not a ControlNet.", node: node.id, port: "controlnet"))
                } else if let encoder = promptEncoder(feeding: node.id, port: "conditioning", in: document),
                          let model = family(of: Self.loader(feeding: encoder.id, port: "textEncoder", in: document)),
                          let problem = ModelCompatibility.controlNetCheck(name: info.name, base: info.baseArchitecture, model: model) {
                    issues.append(.init(severity: .error, code: .familyMismatch, message: "\(title): \(problem)", node: node.id, port: "controlnet"))
                }

            case ImageNodes.decode, ImageNodes.encodeImage:
                guard let vae = vaeFamily(feeding: node.id, in: document) else { continue }
                if node.type == ImageNodes.decode, let latent = latentFamily(of: node.id, in: document),
                   !ModelCompatibility.latentFits(latent: latent, vae: vae.family) {
                    issues.append(.init(severity: .error, code: .familyMismatch,
                                        message: "\(title): the latent comes from a \(latent.title) model, but \(vae.name)\u{2019}s VAE is for \(vae.family.title).",
                                        node: node.id, port: "vae"))
                }
            default:
                continue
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
            // LoRAs: image models, and video models whose variant takes them (Phase 6).
            if let media = definition.requiredMedia, media != .image,
               let source = Self.modelSource(for: node.id, in: document, registry: registry), let lora = source.loras.first,
               !(media == .video && Self.videoRules(source.loader, catalog: catalog)?.supportsLoRA == true) {
                issues.append(.init(severity: .error, code: .loraNotSupported,
                                    message: media == .video
                                        ? "This video model can\u{2019}t use LoRAs. Remove Apply LoRA before \(title)."
                                        : "LoRAs work with image and video models only. Remove Apply LoRA before \(title).",
                                    node: lora.id, port: "model"))
            }
            // Video to video: only variants that can restyle a clip (Phase 6).
            if node.type == BuiltInNodes.videoToVideo, let source = Self.modelSource(for: node.id, in: document, registry: registry),
               let rules = Self.videoRules(source.loader, catalog: catalog), !rules.supportsVideoToVideo {
                issues.append(.init(severity: .error, code: .modelUnsupported,
                                    message: "\(title): \(rules.variant.title) can\u{2019}t restyle a video. Video to video works with Wan 2.1 and LTX-Video 0.9.5 or later.",
                                    node: node.id, port: "model"))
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

    /// The variant rules of the video model a Load Model node loads, when the catalog knows it.
    static func videoRules(_ loader: WorkflowNode, catalog: (any WorkflowModelCatalog)?) -> VideoRules? {
        guard let id = loader.parameters["model"]?.stringValue, let variant = catalog?.model(id: id)?.videoVariant else { return nil }
        return VideoFamilies.rules(variant)
    }

    private func article(_ media: MediaKind) -> String { media == .image || media == .audio ? "an" : "a" }

    private func name(_ node: WorkflowNode, _ definition: NodeDefinition?) -> String {
        node.title ?? definition?.displayName ?? node.type.rawValue
    }
}
