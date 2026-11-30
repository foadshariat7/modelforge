import Foundation

// Node definitions are data: ports, parameters and execution traits. The editor draws nodes from
// them, the validator checks graphs against them and the planner schedules from them, so adding
// a node type never means adding a special case to a view or the engine.

/// What travels along a connection. Ports connect only when their types match.
nonisolated enum PortType: String, Codable, CaseIterable, Sendable {
    // Light values: computed in Swift, cheap to pass around.
    case string, number, boolean
    // Media: files on disk (one or more, e.g. a batch of images).
    case image, video, audio, file
    // Heavy values: live inside an engine process and travel as handles, never copied.
    case model, textEncoder, vae, lora, conditioning, latent

    var title: String {
        switch self {
        case .string: return "Text"
        case .number: return "Number"
        case .boolean: return "Yes/No"
        case .image: return "Image"
        case .video: return "Video"
        case .audio: return "Audio"
        case .file: return "File"
        case .model: return "Model"
        case .textEncoder: return "Text Encoder"
        case .vae: return "VAE"
        case .lora: return "LoRA"
        case .conditioning: return "Conditioning"
        case .latent: return "Latent"
        }
    }

    /// Lives in an engine process and is passed by reference (`ValueHandle`).
    var isEngineHandle: Bool {
        switch self {
        case .model, .textEncoder, .vae, .lora, .conditioning, .latent: return true
        default: return false
        }
    }

    /// Whether an output of this type may feed an input of `input`. Exact matches only for now;
    /// conversions (e.g. number → text) will be explicit nodes, so a graph never converts silently.
    func canConnect(to input: PortType) -> Bool { self == input }
}

nonisolated struct PortDefinition: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var type: PortType
    /// An input that may stay unconnected.
    var isOptional = false
    var help: String?

    init(_ id: String, _ name: String, _ type: PortType, optional: Bool = false, help: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.isOptional = optional
        self.help = help
    }
}

/// A setting edited in the node inspector rather than connected.
nonisolated struct ParameterDefinition: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case text(multiline: Bool)
        /// `integer` values are whole numbers; bounds are inclusive.
        case number(min: Double?, max: Double?, step: Double?, integer: Bool)
        case toggle
        case choice([String])
        case asset(AssetReference.Kind)
        /// An installed model of this media kind (and LoRAs when `lora` is true).
        case model(media: MediaKind?, lora: Bool)
        case seed
        /// An installed add-on of this category, such as a VAE or an embedding (Phase 5).
        case component(ModelCategory)
    }

    var id: String
    var name: String
    var kind: Kind
    var defaultValue: ParameterValue?
    var isRequired = true
    /// Explained in terms of its effect on the output.
    var help: String?
}

nonisolated enum NodeCategory: String, Codable, CaseIterable, Sendable {
    case input, model, processing, generation, output, utility

    var title: String {
        switch self {
        case .input: return "Inputs"
        case .model: return "Models"
        case .processing: return "Processing"
        case .generation: return "Generation"
        case .output: return "Outputs"
        case .utility: return "Utilities"
        }
    }
}

/// How the planner and runner treat a node.
nonisolated struct ExecutionTraits: Codable, Equatable, Sendable {
    enum Lane: String, Codable, Sendable {
        /// Pure Swift computation (text, numbers): instant, no engine.
        case local
        /// Needs an engine and the GPU: runs one at a time on the GPU lane.
        case gpu
        /// File work (saving, converting): no GPU.
        case io
    }

    var lane: Lane
    /// Produces a result the user keeps (saved file, preview); graphs need at least one.
    var isOutput = false
    /// Same inputs and parameters give the same outputs, so results may be reused (Phase 3).
    var isDeterministic = true
}

/// A node type: everything the editor, validator, planner and runner need to know about it.
nonisolated struct NodeDefinition: Codable, Equatable, Sendable, Identifiable {
    var id: NodeTypeID
    /// Bumped when ports or parameters change incompatibly; nodes record the version they used.
    var version: Int = 1
    var displayName: String
    var category: NodeCategory
    var summary: String
    var inputs: [PortDefinition] = []
    var outputs: [PortDefinition] = []
    var parameters: [ParameterDefinition] = []
    var execution: ExecutionTraits
    /// For generation nodes: the media the connected model must produce.
    var requiredMedia: MediaKind?
    /// For generation nodes: the task the connected model must support (e.g. image-to-video).
    var requiredTask: ModelTask?

    func input(_ id: String) -> PortDefinition? { inputs.first { $0.id == id } }
    func output(_ id: String) -> PortDefinition? { outputs.first { $0.id == id } }
    func parameter(_ id: String) -> ParameterDefinition? { parameters.first { $0.id == id } }
}

/// The node types this build knows. Built-ins register at startup; plugins (Phase 8) will add theirs.
nonisolated struct NodeRegistry: Sendable {
    private(set) var definitions: [NodeTypeID: NodeDefinition] = [:]

    init(_ definitions: [NodeDefinition] = []) {
        for definition in definitions { register(definition) }
    }

    /// Registers a definition. A later registration with the same id and a higher version wins.
    mutating func register(_ definition: NodeDefinition) {
        if let existing = definitions[definition.id], existing.version > definition.version { return }
        definitions[definition.id] = definition
    }

    func definition(_ id: NodeTypeID) -> NodeDefinition? { definitions[id] }

    func definitions(in category: NodeCategory) -> [NodeDefinition] {
        definitions.values.filter { $0.category == category }.sorted { $0.displayName < $1.displayName }
    }

    /// The registry with every built-in node.
    static let builtIn = NodeRegistry(BuiltInNodes.all + ImageNodes.all)
}
