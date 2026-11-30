import Foundation

/// Why a connection was refused while editing. The editor never creates a connection the
/// validator would reject for its type or a loop (spec §7.4).
nonisolated enum ConnectionRefusal: Error, Equatable, Sendable {
    case sameNode
    case unknownPort
    case typeMismatch(output: PortType, input: PortType)
    case wouldCreateCycle

    var message: String {
        switch self {
        case .sameNode: return "A node can\u{2019}t connect to itself."
        case .unknownPort: return "That port doesn\u{2019}t exist."
        case .typeMismatch(let output, let input): return "\(output.title) can\u{2019}t connect to \(input.title)."
        case .wouldCreateCycle: return "That connection would make a loop."
        }
    }
}

/// Copied nodes on the pasteboard: the nodes plus the connections between them, with a format
/// version so pastes between app versions go through the same checks as files.
nonisolated struct WorkflowClipboard: Codable, Equatable, Sendable {
    static let pasteboardType = "app.modelforge.workflow-nodes"
    var formatVersion = WorkflowDocument.currentFormatVersion
    var nodes: [WorkflowNode]
    var edges: [WorkflowEdge]
}

/// Edits on a workflow document. Pure value operations, shared by the editor, importers and tests.
nonisolated extension WorkflowDocument {
    /// Adds a node of `type` at `position` with the definition's current version; defaults stay implicit.
    @discardableResult
    mutating func addNode(_ type: NodeTypeID, at position: CanvasPoint, registry: NodeRegistry) -> NodeID {
        let node = WorkflowNode(type: type, typeVersion: registry.definition(type)?.version ?? 1, position: position)
        nodes.append(node)
        return node.id
    }

    /// Removes nodes with their connections and group memberships.
    mutating func removeNodes(_ ids: Set<NodeID>) {
        nodes.removeAll { ids.contains($0.id) }
        edges.removeAll { ids.contains($0.from.node) || ids.contains($0.to.node) }
        for index in groups.indices { groups[index].nodes.removeAll { ids.contains($0) } }
        groups.removeAll { $0.nodes.isEmpty }
    }

    mutating func moveNodes(_ ids: Set<NodeID>, by dx: Double, _ dy: Double) {
        for index in nodes.indices where ids.contains(nodes[index].id) {
            nodes[index].position.x += dx
            nodes[index].position.y += dy
        }
    }

    mutating func setPositions(_ positions: [NodeID: CanvasPoint]) {
        for index in nodes.indices { if let point = positions[nodes[index].id] { nodes[index].position = point } }
    }

    /// Checks a connection from an output to an input without making it.
    func connectionRefusal(from output: PortRef, to input: PortRef, registry: NodeRegistry) -> ConnectionRefusal? {
        if output.node == input.node { return .sameNode }
        guard let source = node(output.node), let target = node(input.node),
              let outputType = registry.definition(source.type)?.output(output.port)?.type,
              let inputType = registry.definition(target.type)?.input(input.port)?.type else { return .unknownPort }
        if !outputType.canConnect(to: inputType) { return .typeMismatch(output: outputType, input: inputType) }
        // A loop would form if the source is already downstream of the target.
        var frontier = [input.node]
        var seen = Set<NodeID>()
        while let id = frontier.popLast() {
            if id == output.node { return .wouldCreateCycle }
            guard seen.insert(id).inserted else { continue }
            frontier += outgoing(id).map(\.to.node)
        }
        return nil
    }

    /// Connects an output to an input, replacing whatever was connected to that input.
    @discardableResult
    mutating func connect(from output: PortRef, to input: PortRef, registry: NodeRegistry) throws -> WorkflowEdge {
        if let refusal = connectionRefusal(from: output, to: input, registry: registry) { throw refusal }
        edges.removeAll { $0.to == input }
        let edge = WorkflowEdge(from: output, to: input)
        edges.append(edge)
        return edge
    }

    mutating func disconnect(_ ids: Set<UUID>) {
        edges.removeAll { ids.contains($0.id) }
    }

    /// Sets a parameter; nil returns it to the definition's default.
    mutating func setParameter(_ id: String, of node: NodeID, to value: ParameterValue?) {
        guard let index = nodes.firstIndex(where: { $0.id == node }) else { return }
        nodes[index].parameters[id] = value
    }

    mutating func setTitle(_ title: String?, of node: NodeID) {
        guard let index = nodes.firstIndex(where: { $0.id == node }) else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        nodes[index].title = trimmed?.isEmpty == false ? trimmed : nil
    }

    // MARK: Groups

    @discardableResult
    mutating func group(_ ids: Set<NodeID>, title: String) -> UUID? {
        let members = nodes.map(\.id).filter { ids.contains($0) }
        guard !members.isEmpty else { return nil }
        for index in groups.indices { groups[index].nodes.removeAll { ids.contains($0) } } // one group per node
        groups.removeAll { $0.nodes.isEmpty }
        let group = WorkflowGroup(title: title, nodes: members)
        groups.append(group)
        return group.id
    }

    mutating func ungroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
    }

    mutating func setGroupCollapsed(_ id: UUID, _ collapsed: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].isCollapsed = collapsed
    }

    func group(containing node: NodeID) -> WorkflowGroup? { groups.first { $0.nodes.contains(node) } }

    // MARK: Copy and paste

    /// The selected nodes and the connections between them (connections to the outside are left out).
    func copy(_ ids: Set<NodeID>) -> WorkflowClipboard {
        WorkflowClipboard(nodes: nodes.filter { ids.contains($0.id) },
                          edges: edges.filter { ids.contains($0.from.node) && ids.contains($0.to.node) })
    }

    /// Pastes with fresh identities, offset so the copy doesn't hide the original. Returns the new node ids.
    @discardableResult
    mutating func paste(_ clipboard: WorkflowClipboard, offset: CanvasPoint) -> [NodeID] {
        var mapping: [NodeID: NodeID] = [:]
        var added: [NodeID] = []
        for var node in clipboard.nodes {
            let fresh = NodeID()
            mapping[node.id] = fresh
            node.id = fresh
            node.position.x += offset.x
            node.position.y += offset.y
            nodes.append(node)
            added.append(fresh)
        }
        for edge in clipboard.edges {
            guard let from = mapping[edge.from.node], let to = mapping[edge.to.node] else { continue }
            edges.append(WorkflowEdge(from: PortRef(node: from, port: edge.from.port), to: PortRef(node: to, port: edge.to.port)))
        }
        return added
    }
}
