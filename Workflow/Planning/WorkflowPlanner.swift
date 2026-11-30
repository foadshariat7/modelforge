import Foundation

/// One node to run, with what it waits for.
nonisolated struct PlanStep: Equatable, Sendable {
    var node: NodeID
    var type: NodeTypeID
    var lane: ExecutionTraits.Lane
    /// Nodes whose outputs this step reads; all appear earlier in the plan.
    var dependencies: [NodeID]
}

/// The order a validated workflow runs in.
nonisolated struct ExecutionPlan: Equatable, Sendable {
    var steps: [PlanStep]
    /// Nodes left out because nothing they produce reaches an output node.
    var skipped: [NodeID]
    /// How many planned steps read each output. When a count reaches zero during a run, an
    /// engine object held there can be released early instead of at the end.
    var consumers: [PortRef: Int]

    var nodeOrder: [NodeID] { steps.map(\.node) }
    var usesGPU: Bool { steps.contains { $0.lane == .gpu } }
}

nonisolated enum PlanningError: LocalizedError, Equatable {
    case invalid([ValidationIssue])

    var errorDescription: String? {
        switch self {
        case .invalid(let issues):
            return issues.first?.message ?? "The workflow can\u{2019}t run yet."
        }
    }
}

/// Turns a validated workflow into an ordered plan. Deterministic: the same document always gives
/// the same order (ties follow the order nodes appear in the document).
nonisolated struct WorkflowPlanner: Sendable {
    var registry: NodeRegistry = .builtIn

    func plan(_ document: WorkflowDocument, validation: ValidationReport? = nil) throws -> ExecutionPlan {
        let report = validation ?? WorkflowValidator(registry: registry).validate(document)
        guard report.canRun else { throw PlanningError.invalid(report.errors) }

        // Keep what contributes to an output; with no output node, run everything (useful while building).
        let outputs = document.nodes.filter { registry.definition($0.type)?.execution.isOutput == true }.map(\.id)
        var needed = Set<NodeID>()
        if outputs.isEmpty {
            needed = Set(document.nodes.map(\.id))
        } else {
            var frontier = outputs
            while let id = frontier.popLast() {
                guard needed.insert(id).inserted else { continue }
                frontier += document.incoming(id).map(\.from.node)
            }
        }

        // Kahn's algorithm with a stable tie-break by document order.
        let index = Dictionary(uniqueKeysWithValues: document.nodes.enumerated().map { ($1.id, $0) })
        let edges = document.edges.filter { needed.contains($0.from.node) && needed.contains($0.to.node) }
        var remaining: [NodeID: Int] = Dictionary(uniqueKeysWithValues: needed.map { ($0, 0) })
        for edge in edges { remaining[edge.to.node, default: 0] += 1 }
        var ready = needed.filter { remaining[$0] == 0 }.sorted { index[$0]! < index[$1]! }
        var steps: [PlanStep] = []
        while !ready.isEmpty {
            let id = ready.removeFirst()
            let node = document.node(id)!
            let dependencies = Array(Set(edges.filter { $0.to.node == id }.map(\.from.node))).sorted { index[$0]! < index[$1]! }
            steps.append(PlanStep(node: id, type: node.type, lane: registry.definition(node.type)?.execution.lane ?? .local,
                                  dependencies: dependencies))
            for edge in edges where edge.from.node == id {
                remaining[edge.to.node]! -= 1
                if remaining[edge.to.node] == 0 {
                    ready.append(edge.to.node)
                    ready.sort { index[$0]! < index[$1]! }
                }
            }
        }

        var consumers: [PortRef: Int] = [:]
        for edge in edges { consumers[edge.from, default: 0] += 1 }
        let skipped = document.nodes.map(\.id).filter { !needed.contains($0) }
        return ExecutionPlan(steps: steps, skipped: skipped, consumers: consumers)
    }
}
