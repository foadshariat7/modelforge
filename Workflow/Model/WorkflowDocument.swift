import Foundation

// The workflow document: what a `.mfworkflow` file holds. Pure data (no UI, no backend), so it
// can be saved, diffed, validated and planned anywhere. Binaries are never embedded: images,
// video and audio are referenced by `AssetReference`.

/// A saved node graph.
nonisolated struct WorkflowDocument: Codable, Equatable, Sendable, Identifiable {
    /// Bumped when the file layout changes; `WorkflowFormat.upgrade` converts older files.
    static let currentFormatVersion = 1

    var formatVersion: Int = WorkflowDocument.currentFormatVersion
    var id: UUID = UUID()
    var name: String
    var nodes: [WorkflowNode] = []
    var edges: [WorkflowEdge] = []
    /// Visual groups on the canvas (Phase 2); no effect on execution.
    var groups: [WorkflowGroup] = []
    var metadata = WorkflowMetadata()

    init(name: String, nodes: [WorkflowNode] = [], edges: [WorkflowEdge] = [], groups: [WorkflowGroup] = []) {
        self.name = name
        self.nodes = nodes
        self.edges = edges
        self.groups = groups
    }

    func node(_ id: NodeID) -> WorkflowNode? { nodes.first { $0.id == id } }

    /// Edges arriving at a node.
    func incoming(_ id: NodeID) -> [WorkflowEdge] { edges.filter { $0.to.node == id } }

    /// Edges leaving a node.
    func outgoing(_ id: NodeID) -> [WorkflowEdge] { edges.filter { $0.from.node == id } }
}

nonisolated struct WorkflowMetadata: Codable, Equatable, Sendable {
    var createdAt = Date()
    var modifiedAt = Date()
    /// Incremented on every save; generation records store it for reproducibility.
    var revision = 0
    var notes = ""
    /// The app version that last wrote the file (informational).
    var appVersion: String?
}

/// A node's identity within one workflow.
nonisolated struct NodeID: Hashable, Codable, Sendable, CustomStringConvertible {
    var rawValue: UUID
    init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UUID.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    var description: String { rawValue.uuidString }
}

/// A node type's stable identifier, e.g. "core.textToImage". Third-party nodes use their own prefix.
nonisolated struct NodeTypeID: Hashable, Codable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    var rawValue: String
    init(_ rawValue: String) { self.rawValue = rawValue }
    init(stringLiteral value: String) { rawValue = value }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    var description: String { rawValue }
}

/// One node in a workflow: which type it is, where it sits, and its parameter values.
nonisolated struct WorkflowNode: Codable, Equatable, Sendable, Identifiable {
    var id = NodeID()
    var type: NodeTypeID
    /// The definition version this node was created with (`NodeDefinition.version`).
    var typeVersion = 1
    /// A user-given title; the definition's display name is used when nil.
    var title: String?
    var position = CanvasPoint()
    var parameters: [String: ParameterValue] = [:]

    init(id: NodeID = NodeID(), type: NodeTypeID, typeVersion: Int = 1, title: String? = nil,
         position: CanvasPoint = CanvasPoint(), parameters: [String: ParameterValue] = [:]) {
        self.id = id
        self.type = type
        self.typeVersion = typeVersion
        self.title = title
        self.position = position
        self.parameters = parameters
    }
}

nonisolated struct CanvasPoint: Codable, Equatable, Sendable {
    var x: Double = 0
    var y: Double = 0
}

/// One end of a connection: a node and the name of one of its ports.
nonisolated struct PortRef: Hashable, Codable, Sendable, CustomStringConvertible {
    var node: NodeID
    var port: String
    var description: String { "\(node).\(port)" }
}

/// A connection from an output port to an input port.
nonisolated struct WorkflowEdge: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var from: PortRef
    var to: PortRef

    init(id: UUID = UUID(), from: PortRef, to: PortRef) {
        self.id = id
        self.from = from
        self.to = to
    }
}

nonisolated struct WorkflowGroup: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var title: String
    var nodes: [NodeID]
    var isCollapsed = false
}

// MARK: - Values

/// A parameter value as stored in the file: plain JSON (string, number, true/false, a list) or
/// an asset reference. Numbers are JSON numbers, exact for integers up to 2^53 (seeds fit).
nonisolated enum ParameterValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case asset(AssetReference)
    case list([ParameterValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([ParameterValue].self) { self = .list(value) }
        else { self = .asset(try container.decode(AssetReference.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .asset(let value): try container.encode(value)
        case .list(let value): try container.encode(value)
        }
    }

    var stringValue: String? { if case .string(let value) = self { return value } else { return nil } }
    var numberValue: Double? { if case .number(let value) = self { return value } else { return nil } }
    var boolValue: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    var assetValue: AssetReference? { if case .asset(let value) = self { return value } else { return nil } }
}

/// A file the workflow uses (a start image, a reference clip). Stored as a path, never as bytes.
/// Paths inside the workflow's folder are saved relative to it, so a folder can be moved or shared.
nonisolated struct AssetReference: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case image, video, audio, file }
    var kind: Kind
    /// Absolute, or relative to the workflow file's folder.
    var path: String
    /// When known, used to notice a file that changed since the workflow was saved.
    var sha256: String?

    /// The file's location, resolving a relative path against the workflow's folder.
    func resolved(relativeTo folder: URL?) -> URL {
        if path.hasPrefix("/") || folder == nil { return URL(fileURLWithPath: path) }
        return folder!.appendingPathComponent(path)
    }
}
