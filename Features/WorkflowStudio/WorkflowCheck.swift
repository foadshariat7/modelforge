import Foundation

/// "Check Workflow": validates, plans and shows the run order, and really runs the nodes that need
/// no model (text, numbers, seeds, math, file inputs) so their results can be inspected. Nodes
/// that need a model are not simulated: nothing pretends to generate.
nonisolated struct WorkflowCheckResult: Equatable, Sendable {
    var report: ValidationReport
    /// Run order (1-based) of every planned node; empty when the workflow can't run.
    var stepNumbers: [NodeID: Int] = [:]
    /// Planned nodes that need a model engine, which this check doesn't run.
    var engineSteps: [NodeID] = []
    /// Nodes left out because they don't lead to an output.
    var skipped: [NodeID] = []
    /// Values produced by the nodes this check ran.
    var values: [PortRef: WorkflowValue] = [:]
    /// Why a light node failed, if one did.
    var failure: String?

    var summary: String {
        if !report.canRun {
            let count = report.errors.count
            return count == 1 ? "1 problem to fix before this workflow can run." : "\(count) problems to fix before this workflow can run."
        }
        if let failure { return failure }
        let steps = stepNumbers.count
        var text = steps == 1 ? "Ready: 1 step." : "Ready: \(steps) steps in the order shown."
        if !engineSteps.isEmpty {
            text += " Text and number nodes ran now; nodes that need a model run when you press Run."
        }
        if !skipped.isEmpty { text += " \(skipped.count) node\(skipped.count == 1 ? "" : "s") don\u{2019}t lead to an output and won\u{2019}t run." }
        return text
    }
}

@MainActor
enum WorkflowCheck {
    static func run(_ document: WorkflowDocument, registry: NodeRegistry = .builtIn, catalog: (any WorkflowModelCatalog)?,
                    workflowFolder: URL?) async -> WorkflowCheckResult {
        let report = WorkflowValidator(registry: registry, catalog: catalog).validate(document)
        var result = WorkflowCheckResult(report: report)
        guard report.canRun, let plan = try? WorkflowPlanner(registry: registry).plan(document, validation: report) else { return result }
        result.skipped = plan.skipped
        for (index, step) in plan.steps.enumerated() { result.stepNumbers[step.node] = index + 1 }

        // The nodes this check can run: handled by the Swift executor, with every input also runnable here.
        let core = CoreNodeExecutor()
        var light = Set<NodeID>()
        for step in plan.steps {
            guard let definition = registry.definition(step.type) else { continue }
            if core.canExecute(definition) && step.dependencies.allSatisfy(light.contains) {
                light.insert(step.node)
            } else {
                result.engineSteps.append(step.node)
            }
        }
        guard !light.isEmpty else { return result }

        var subset = WorkflowDocument(name: document.name)
        subset.nodes = document.nodes.filter { light.contains($0.id) }
        subset.edges = document.edges.filter { light.contains($0.from.node) && light.contains($0.to.node) }
        do {
            let subPlan = try WorkflowPlanner(registry: registry).plan(subset)
            let run = try await WorkflowRunner(registry: registry, core: core, backends: [])
                .run(subset, plan: subPlan, outputDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("ModelForgeChecks"),
                     workflowFolder: workflowFolder)
            result.values = run.values
        } catch {
            result.failure = error.localizedDescription
        }
        return result
    }
}
