import Foundation
import Observation
import SwiftData

/// Runs workflows for real: checks what would block a run, runs a snapshot of the workflow
/// through the engine (via the shared generation queue), shows each node's state as it goes,
/// stops on request, and records every run with its log. One workflow runs at a time; the queue
/// runs one generation at a time anyway. Lives in AppState, so a run continues while you look at
/// other screens.
@MainActor
@Observable
final class WorkflowRunController {
    /// A node's live state during and after a run.
    struct NodeLive: Equatable {
        var status: NodeRunStatus = .pending
        /// "Loading SDXL", "Step 12 of 30", "Decoding".
        var detail: String?
        /// 0…1 while steps are known.
        var fraction: Double?
        /// The latest preview from the engine (PNG/JPEG data).
        var preview: Data?
        /// Files the node produced or received (generation, Save and Preview nodes).
        var files: [URL] = []
        var startedAt: Date?
        var finishedAt: Date?
    }

    enum State: Equatable {
        case idle, running
        case finished(WorkflowRunRecord.Outcome, String?)
    }

    private(set) var state: State = .idle
    /// The workflow this state belongs to (the editor shows it only for that workflow).
    private(set) var workflowID: UUID?
    private(set) var nodes: [NodeID: NodeLive] = [:]
    private(set) var stepNumbers: [NodeID: Int] = [:]
    private(set) var current: NodeID?
    /// The document that is running or ran last.
    private(set) var snapshot: WorkflowDocument?
    private(set) var runRecordID: UUID?
    private(set) var log: [WorkflowRunLogEntry] = []
    /// Results the last run saved to the Gallery.
    private(set) var savedCount = 0
    /// The seed the engine used, per generation node, in the last run.
    private(set) var seeds: [NodeID: UInt32] = [:]
    /// Bumped when a run record is written, so history lists refresh.
    private(set) var historyVersion = 0

    var isRunning: Bool { state == .running }

    @ObservationIgnored private let registry: NodeRegistry
    @ObservationIgnored private let gallery: GalleryStore
    @ObservationIgnored let engine: EngineNodeBackend
    @ObservationIgnored let output: OutputNodeExecutor
    @ObservationIgnored private var runner: WorkflowRunner?
    @ObservationIgnored private var stopRequested = false
    /// The previous run folder of each workflow, kept for its previews until the next run.
    @ObservationIgnored private var previousFolder: [UUID: URL] = [:]
    @ObservationIgnored var engineReady: () -> Bool = { true }
    @ObservationIgnored var catalog: () -> (any WorkflowModelCatalog)? = { nil }
    @ObservationIgnored var resolveModel: (String) -> RunnableModel?
    @ObservationIgnored var budget: () -> MemoryBudget?
    @ObservationIgnored var runsRoot: URL = RunFolders.root
    /// Tests fix the seeds drawn by empty Seed nodes.
    @ObservationIgnored var core = CoreNodeExecutor()

    init(registry: NodeRegistry = .builtIn, queue: GenerationQueue, gallery: GalleryStore, galleryFolder: @escaping () -> URL,
         resolveModel: @escaping (String) -> RunnableModel?, budget: @escaping () -> MemoryBudget? = { nil }) {
        self.registry = registry
        self.gallery = gallery
        self.resolveModel = resolveModel
        self.budget = budget
        engine = EngineNodeBackend(queue: queue, resolveModel: resolveModel)
        output = OutputNodeExecutor(gallery: gallery, destination: galleryFolder)
    }

    // MARK: Before a run

    /// Why Run is unavailable, in words shown next to the button; nil when ready.
    func blocker(for document: WorkflowDocument, report: ValidationReport) -> String? {
        if isRunning { return workflowID == document.id ? nil : "Another workflow is running. Stop it or wait for it to finish." }
        if document.nodes.isEmpty { return "Add nodes to run this workflow." }
        if !report.canRun {
            return report.errors.count == 1 ? "Fix 1 problem to run: \(report.errors[0].message)"
                : "Fix \(report.errors.count) problems to run. Nodes marked \u{26A0} show what to change."
        }
        if needsEngine(document) && !engineReady() { return "Finish setting up the engine (Settings \u{2192} Engines) to run models." }
        return nil
    }

    /// A generation node that probably won't fit in memory, worded like the workspaces' warning.
    func memoryWarning(for document: WorkflowDocument) -> String? {
        guard let budget = budget() else { return nil }
        for node in document.nodes where WorkflowRequestBuilder.generationTypes.contains(node.type) {
            guard let spec = spec(for: node.id, in: document),
                  let definition = registry.definition(node.type) else { continue }
            // A start image's size isn't known before the run; the model's usual size is assumed.
            var inputs: [String: WorkflowValue] = [:]
            if definition.inputs.contains(where: { $0.id == "image" }) { inputs["image"] = .media([URL(fileURLWithPath: "/dev/null")], .image) }
            var parameters: [String: ParameterValue] = [:]
            for parameter in definition.parameters { parameters[parameter.id] = node.parameters[parameter.id] ?? parameter.defaultValue }
            guard let payload = try? WorkflowRequestBuilder.payload(type: node.type, explicit: node.parameters, parameters: parameters,
                                                                    inputs: inputs, spec: spec) else { continue }
            let bytes = WorkflowRequestBuilder.estimatedBytes(payload, spec: spec)
            if budget.tier(forRequiredBytes: bytes) == .insufficient {
                let title = node.title ?? definition.displayName
                return "\(title): \(spec.model.name) needs about \(ByteFormatting.estimate(bytes)), but this Mac has \(ByteFormatting.string(budget.usableBytes)) for AI models, so it will probably fail or be very slow. Try a smaller size or fewer frames."
            }
        }
        return fineNodeMemoryWarning(for: document, budget: budget)
    }

    /// Fine-grained graphs keep every model they sample with loaded until the run ends (a base
    /// and its refiner, for example), so their estimates add up (Phase 5).
    private func fineNodeMemoryWarning(for document: WorkflowDocument, budget: MemoryBudget) -> String? {
        var models: [String: RunnableModel] = [:]
        for node in document.nodes where node.type == ImageNodes.sample {
            if let spec = spec(for: node.id, in: document) { models[spec.model.id] = spec.model }
        }
        guard models.count > 1 else {
            guard let model = models.values.first else { return nil }
            let estimate = MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: .image,
                                                    settings: .defaults(for: model.architecture, mediaKind: .image, modelName: model.name))
            guard budget.tier(for: estimate) == .insufficient else { return nil }
            return "\(model.name) needs about \(ByteFormatting.estimate(estimate.recommendedBytes)), but this Mac has \(ByteFormatting.string(budget.usableBytes)) for AI models, so it will probably fail or be very slow."
        }
        let total = models.values.reduce(UInt64(0)) { sum, model in
            sum + MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: .image,
                                           settings: .defaults(for: model.architecture, mediaKind: .image, modelName: model.name)).recommendedBytes
        }
        guard budget.tier(forRequiredBytes: total) == .insufficient else { return nil }
        let names = models.values.map(\.name).sorted().joined(separator: " and ")
        return "This workflow keeps \(names) loaded together: about \(ByteFormatting.estimate(total)), but this Mac has \(ByteFormatting.string(budget.usableBytes)) for AI models, so it will probably fail or be very slow."
    }

    private func needsEngine(_ document: WorkflowDocument) -> Bool {
        document.nodes.contains { EngineNodeBackend.handled.contains($0.type) }
    }

    /// The model (and LoRAs) feeding a generation node, as installed now.
    func spec(for node: NodeID, in document: WorkflowDocument) -> ModelSpec? {
        guard let source = WorkflowValidator.modelSource(for: node, in: document, registry: registry),
              let id = source.loader.parameters["model"]?.stringValue, let model = resolveModel(id) else { return nil }
        var spec = ModelSpec(model: model)
        for lora in source.loras.reversed() {
            guard let id = lora.parameters["lora"]?.stringValue, let file = resolveModel(id), let path = file.loraFile else { continue }
            spec.loras.append(LoRASelection(id: file.id, name: file.name, path: path,
                                            weight: lora.parameters["weight"]?.numberValue ?? 1, sizeBytes: file.variant.diskBytes))
        }
        return spec
    }

    // MARK: Running

    /// Runs a copy of `document`. Returns when the run has ended (finished, failed or stopped).
    func run(_ document: WorkflowDocument, workflowFolder: URL?) async {
        guard !isRunning else { return }
        let report = WorkflowValidator(registry: registry, catalog: catalog()).validate(document)
        let started = Date()
        reset(for: document)
        state = .running
        stopRequested = false

        // The run record, written first so even a crash leaves a trace.
        let context = WorkflowRunContext(workflowID: document.id, workflowName: document.name, workflowRevision: document.metadata.revision)
        let record = WorkflowRunRecord(id: context.recordID, workflowID: document.id, workflowName: document.name,
                                       workflowRevision: document.metadata.revision, startedAt: started,
                                       snapshotData: (try? WorkflowFormat.encode(document)) ?? Data())
        runRecordID = record.id
        insert(record)
        note("Run started (\(document.nodes.count) nodes)")

        let plan: ExecutionPlan
        do {
            guard report.canRun else { throw WorkflowRunError.invalid(report.errors) }
            plan = try WorkflowPlanner(registry: registry).plan(document, validation: report)
        } catch {
            finish(record, context: context, outcome: .failed, message: error.localizedDescription, folder: nil)
            return
        }
        for (index, step) in plan.steps.enumerated() { stepNumbers[step.node] = index + 1 }
        for id in plan.skipped { nodes[id]?.status = .skipped }

        engine.context = context
        output.context = context
        let runner = WorkflowRunner(registry: registry, core: core, backends: [engine, output])
        self.runner = runner
        if stopRequested { runner.cancel() }

        let folder = runsRoot.appendingPathComponent(context.recordID.uuidString, isDirectory: true)
        let outcome: Result<WorkflowRunResult, Error>
        do {
            outcome = .success(try await runner.run(document, plan: plan, outputDirectory: runsRoot, workflowFolder: workflowFolder,
                                                    runID: context.recordID) { [weak self] event in
                self?.apply(event)
            })
        } catch {
            outcome = .failure(error)
        }
        // Whatever happened, the engine lets go of this run's objects and of the engine itself.
        await engine.endRun(context.recordID)
        do {
            let result = try outcome.get()
            for (id, received) in result.outputs {
                let files = received.values.flatMap { value -> [URL] in if case .media(let urls, _) = value { return urls } else { return [] } }
                if !files.isEmpty { nodes[id]?.files = files }
            }
            for (id, run) in result.nodes where nodes[id]?.status != run.status { nodes[id]?.status = run.status }
            finish(record, context: context, outcome: .succeeded, message: nil, folder: folder)
        } catch let error as WorkflowRunError {
            for (id, live) in nodes where live.status == .running || live.status == .pending {
                nodes[id]?.status = error == .cancelled ? .cancelled : (live.status == .running ? .failed(error.localizedDescription) : .pending)
            }
            finish(record, context: context, outcome: error == .cancelled ? .cancelled : .failed, message: error.localizedDescription, folder: folder)
        } catch {
            finish(record, context: context, outcome: .failed, message: error.localizedDescription, folder: folder)
        }
    }

    func stop() {
        guard isRunning else { return }
        stopRequested = true
        note("Stop requested")
        runner?.cancel()
    }

    /// Clears the state shown on the canvas (after editing, or Dismiss).
    func dismiss() {
        guard !isRunning else { return }
        state = .idle
        nodes = [:]
        stepNumbers = [:]
        current = nil
    }

    // MARK: History

    /// Runs still marked running come from a previous launch that quit or crashed mid-run.
    func markInterruptedRuns() {
        let running = WorkflowRunRecord.Outcome.running.rawValue
        let stale = (try? gallery.context.fetch(FetchDescriptor<WorkflowRunRecord>(predicate: #Predicate { $0.outcomeRaw == running }))) ?? []
        guard !stale.isEmpty else { return }
        for record in stale {
            record.outcome = .failed
            record.message = "Interrupted: ModelForge quit while it ran."
        }
        save()
    }

    func history(for workflowID: UUID, limit: Int = 20) -> [WorkflowRunRecord] {
        _ = historyVersion
        var descriptor = FetchDescriptor<WorkflowRunRecord>(predicate: #Predicate { $0.workflowID == workflowID },
                                                            sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        descriptor.fetchLimit = limit
        return (try? gallery.context.fetch(descriptor)) ?? []
    }

    func runRecord(id: UUID) -> WorkflowRunRecord? {
        var descriptor = FetchDescriptor<WorkflowRunRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? gallery.context.fetch(descriptor).first
    }

    // MARK: Internals

    private func reset(for document: WorkflowDocument) {
        workflowID = document.id
        snapshot = document
        nodes = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.id, NodeLive()) })
        stepNumbers = [:]
        current = nil
        log = []
        savedCount = 0
        seeds = [:]
        // The previous run's previews are replaced by this run's.
        if let old = previousFolder.removeValue(forKey: document.id) { RunFolders.remove(old) }
    }

    private func apply(_ event: WorkflowRunEvent) {
        switch event {
        case .nodeStarted(let id):
            current = id
            nodes[id]?.status = .running
            nodes[id]?.startedAt = .now
            nodes[id]?.detail = nil
            note("Started", node: id)
        case .nodeProgress(let id, let progress):
            switch progress {
            case .status(let text):
                nodes[id]?.detail = text
                note(text, node: id)
            case .step(let step, let total):
                nodes[id]?.detail = total > 0 ? "Step \(step) of \(total)" : nil
                nodes[id]?.fraction = total > 0 ? Double(step) / Double(total) : nil
            case .preview(let data):
                nodes[id]?.preview = data
            }
        case .nodeFinished(let id):
            nodes[id]?.status = .succeeded
            nodes[id]?.finishedAt = .now
            nodes[id]?.detail = nil
            nodes[id]?.fraction = nil
            if let seconds = duration(of: id) { note(String(format: "Finished in %.1f s", seconds), node: id) } else { note("Finished", node: id) }
            if current == id { current = nil }
        case .nodeFailed(let id, let message):
            nodes[id]?.status = .failed(message)
            nodes[id]?.finishedAt = .now
            nodes[id]?.detail = nil
            note("Failed: \(message)", node: id)
        }
        // Generated files are known once the engine adapter has the record.
        if case .nodeFinished(let id) = event, let context = engine.context {
            let files = context.producedFiles[id] ?? []
            if !files.isEmpty { nodes[id]?.files = files }
        }
    }

    private func duration(of id: NodeID) -> Double? {
        guard let start = nodes[id]?.startedAt, let end = nodes[id]?.finishedAt else { return nil }
        return end.timeIntervalSince(start)
    }

    private func note(_ text: String, node: NodeID? = nil) {
        log.append(WorkflowRunLogEntry(date: .now, node: node?.rawValue, text: text))
    }

    private func finish(_ record: WorkflowRunRecord, context: WorkflowRunContext, outcome: WorkflowRunRecord.Outcome, message: String?, folder: URL?) {
        current = nil
        runner = nil
        engine.context = nil
        output.context = nil
        switch outcome {
        case .succeeded: note("Run finished")
        case .cancelled: note("Run stopped")
        default: note("Run failed: \(message ?? "unknown error")")
        }

        let document = snapshot
        let titles = Dictionary(uniqueKeysWithValues: (document?.nodes ?? []).map {
            ($0.id, $0.title ?? registry.definition($0.type)?.displayName ?? $0.type.rawValue)
        })
        let summaries = (document?.nodes ?? []).map { node -> WorkflowRunNodeSummary in
            let live = nodes[node.id] ?? NodeLive()
            var status = "pending", failure: String?
            switch live.status {
            case .pending: status = "pending"
            case .running: status = "running"
            case .succeeded: status = "succeeded"
            case .skipped: status = "skipped"
            case .cancelled: status = "cancelled"
            case .failed(let text): status = "failed"; failure = text
            }
            return WorkflowRunNodeSummary(node: node.id.rawValue, title: titles[node.id] ?? "", status: status,
                                          backend: nil, seconds: duration(of: node.id), seed: context.seeds[node.id], message: failure)
        }
        record.finishedAt = .now
        record.outcome = outcome
        record.message = message
        record.nodesData = (try? JSONEncoder().encode(summaries)) ?? Data()
        record.logData = (try? JSONEncoder().encode(log)) ?? Data()
        record.savedRecordIDs = context.savedRecordIDs
        savedCount = context.savedRecordIDs.count
        seeds = context.seeds
        save()

        if let folder, let id = workflowID { tidy(folder, workflow: id, context: context) }
        state = .finished(outcome, message)
    }

    /// Saved results now live in the Gallery, so nodes showing them point there. Preview nodes
    /// keep their run-folder files (and the folder) until the workflow's next run; any other
    /// intermediate file is removed with the folder now.
    private func tidy(_ folder: URL, workflow: UUID, context: WorkflowRunContext) {
        let previews = Set((snapshot?.nodes ?? []).filter { $0.type == BuiltInNodes.previewImage }.map(\.id))
        let prefix = folder.standardizedFileURL.path + "/"
        func inFolder(_ url: URL) -> Bool { url.standardizedFileURL.path.hasPrefix(prefix) }
        for (id, live) in nodes where !previews.contains(id) && live.files.contains(where: inFolder) {
            var kept: [URL] = []
            for file in live.files {
                if !inFolder(file) { kept.append(file); continue }
                if let record = context.record(for: file), record.workflowRunID != nil {
                    for saved in record.files where !kept.contains(saved) { kept.append(saved) }
                }
            }
            nodes[id]?.files = kept
        }
        if nodes.values.contains(where: { $0.files.contains(where: inFolder) }) {
            previousFolder[workflow] = folder
        } else {
            RunFolders.remove(folder)
        }
    }

    private func insert(_ record: WorkflowRunRecord) {
        gallery.context.insert(record)
        save()
    }

    private func save() {
        try? gallery.context.save()
        historyVersion += 1
    }
}
