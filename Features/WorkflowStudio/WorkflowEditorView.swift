import AppKit
import SwiftUI

/// The open workflow: canvas in the center, inspector on the right, Check Workflow below it.
struct WorkflowEditorView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.undoManager) private var undoManager
    @Bindable var session: WorkflowSession
    @Bindable var editor: WorkflowEditorModel
    @State private var showingPalette = false
    @State private var pending: PendingConnection?
    @State private var showMinimap = true
    @State private var check: WorkflowCheckResult?
    @State private var checking = false
    @State private var confirmClose = false
    /// A generation node probably won't fit in memory: asks before running.
    @State private var memoryWarning: String?
    @State private var canvasSize = CGSize(width: 800, height: 600)
    /// Installed models with support and memory facts. Computed once (it reads files), refreshed
    /// when the Library changes, never on every canvas frame.
    @State private var options: [WorkflowModelOption] = []

    var body: some View {
        WorkspaceShell {
            canvas(options: options)
        } inspector: {
            NodeInspector(model: editor, options: options, budget: appState.memoryBudget, check: check,
                      run: showsRun ? runs : nil, history: { runs.history(for: editor.document.id) },
                      recommended: recommendedValues, openRun: openRun)
        } footer: {
            runBar
        }
        .navigationTitle(editor.document.name + (editor.isDirty ? " \u{2014} Edited" : ""))
        .toolbar { toolbar }
        .onAppear {
            editor.undoManager = undoManager
            options = modelOptions
        }
        .onChange(of: appState.library.models.map(\.id)) { _, _ in options = modelOptions }
        .onChange(of: editor.document) { _, _ in check = nil }
        .onDisappear { session.autosaveNow() }
        .alert("This may not fit in memory", isPresented: Binding(get: { memoryWarning != nil }, set: { if !$0 { memoryWarning = nil } })) {
            Button("Run Anyway") { startRun(confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(memoryWarning ?? "")
        }
        .confirmationDialog("Save changes to \u{201C}\(editor.document.name)\u{201D}?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Save") { if session.save() { session.close() } }
            Button("Don\u{2019}t Save", role: .destructive) { session.close(discardChanges: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If you don\u{2019}t save, your changes since the last save are lost.")
        }
    }

    // MARK: Canvas

    private func canvas(options: [WorkflowModelOption]) -> some View {
        let names = Dictionary(options.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return WorkflowCanvasView(model: editor, stepNumbers: showsRun ? runs.stepNumbers : check?.stepNumbers ?? [:],
                                  runDisplay: runDisplay, modelName: { names[$0] },
                                  onDropOnEmpty: { connection in
                                      pending = connection
                                      showingPalette = true
                                  },
                                  onAddNode: { pending = nil; showingPalette = true })
            .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
            .overlay(alignment: .bottomTrailing) {
                if showMinimap && !editor.document.nodes.isEmpty {
                    MinimapView(model: editor, viewSize: canvasSize).padding(StudioTokens.Space.s)
                }
            }
            .overlay(alignment: .top) {
                if let message = editor.connectionMessage {
                    HStack {
                        StatusNotice(text: message, tone: .caution)
                        Button { editor.connectionMessage = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).accessibilityLabel("Dismiss")
                    }
                    .padding(.horizontal, StudioTokens.Space.m).padding(.vertical, StudioTokens.Space.xs)
                    .background(.regularMaterial, in: Capsule())
                    .padding(StudioTokens.Space.s)
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(4))
                        if editor.connectionMessage == message { editor.connectionMessage = nil }
                    }
                }
            }
            .overlay {
                if editor.document.nodes.isEmpty {
                    StudioEmptyState(symbol: "point.3.connected.trianglepath.dotted", title: "An empty workflow",
                                     message: "Add nodes and connect them: a prompt and a model into a generator, then into Save.") {
                        Button("Add Node\u{2026}") { pending = nil; showingPalette = true }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .popover(isPresented: $showingPalette, arrowEdge: .top) {
                NodePalette(registry: editor.registry, pending: pending) { definition in
                    add(definition)
                    showingPalette = false
                }
            }
            .onCommand(#selector(NSText.copy(_:))) { editor.copySelection() }
            .onCommand(#selector(NSText.cut(_:))) { editor.cutSelection() }
            .onCommand(#selector(NSText.paste(_:))) { editor.paste() }
            .onCommand(#selector(NSText.selectAll(_:))) { editor.selectAll() }
            .onCommand(#selector(NSText.delete(_:))) { editor.deleteSelection() }
    }

    /// Adds a node at the dropped connection (connecting it) or in the middle of the view.
    private func add(_ definition: NodeDefinition) {
        if let pending {
            let id = editor.addNode(definition.id, at: CanvasPoint(x: pending.at.x + (pending.fromInput ? -CanvasGeometry.nodeWidth - 40 : 40), y: pending.at.y - 20))
            if pending.fromInput, let port = definition.outputs.first(where: { $0.type.canConnect(to: pending.type) }) {
                editor.connect(PortRef(node: id, port: port.id), pending.from)
            } else if !pending.fromInput, let port = definition.inputs.first(where: { pending.type.canConnect(to: $0.type) }) {
                editor.connect(pending.from, PortRef(node: id, port: port.id))
            }
        } else {
            let center = editor.viewport.toCanvas(CGPoint(x: canvasSize.width / 2 - CanvasGeometry.nodeWidth / 2 * editor.viewport.zoom,
                                                          y: canvasSize.height / 2 - 60 * editor.viewport.zoom))
            editor.addNode(definition.id, at: CanvasPoint(x: center.x, y: center.y))
        }
        pending = nil
    }

    // MARK: Running

    private var runs: WorkflowRunController { appState.workflowRuns }

    /// The run state belongs to this workflow (another workflow's run isn't shown here).
    private var showsRun: Bool { runs.workflowID == editor.document.id && runs.state != .idle }

    private var runDisplay: [NodeID: NodeRunDisplay] {
        guard showsRun else { return [:] }
        var result: [NodeID: NodeRunDisplay] = [:]
        for node in editor.document.nodes {
            guard let live = runs.nodes[node.id] else { continue }
            let definition = editor.registry.definition(node.type)
            result[node.id] = NodeRunDisplay(status: live.status, fraction: live.fraction, detail: live.detail, preview: live.preview,
                                             files: live.files, fileType: definition?.outputs.first?.type ?? definition?.inputs.first?.type)
        }
        return result
    }

    private var runBlocker: String? { runs.blocker(for: editor.document, report: editor.report) }

    private func startRun(confirmed: Bool = false) {
        guard runBlocker == nil, !runs.isRunning else { return }
        if !confirmed, let warning = runs.memoryWarning(for: editor.document) {
            memoryWarning = warning
            return
        }
        check = nil
        let document = editor.document
        let folder = editor.fileURL?.deletingLastPathComponent()
        Task { await runs.run(document, workflowFolder: folder) }
    }

    /// Frees the loaded model, then runs again (after running out of memory).
    private func freeMemoryAndRun() {
        Task {
            await appState.imageBackend.unload()
            startRun(confirmed: true)
        }
    }

    private func openRun(_ run: WorkflowRunRecord) {
        session.openRunSnapshot(run)
    }

    /// The recommended values of the model feeding a generation node (shown for unchanged settings).
    private func recommendedValues(_ node: WorkflowNode) -> [String: Double] {
        guard WorkflowRequestBuilder.generationTypes.contains(node.type) || node.type == ImageNodes.sample,
              let spec = runs.spec(for: node.id, in: editor.document) else { return [:] }
        return WorkflowRequestBuilder.recommended(type: node.type, model: spec.model)
    }

    private var runStatus: (text: String, tone: StatusNotice.Tone)? {
        guard showsRun else { return nil }
        switch runs.state {
        case .running:
            let total = runs.stepNumbers.count
            guard let current = runs.current, let node = editor.document.node(current) ?? runs.snapshot?.node(current) else {
                return ("Running\u{2026}", .info)
            }
            let title = node.title ?? editor.registry.definition(node.type)?.displayName ?? "Node"
            let detail = runs.nodes[current]?.detail.map { ": \($0)" } ?? ""
            return ("Step \(runs.stepNumbers[current] ?? 0) of \(total), \(title)\(detail)", .info)
        case .finished(.succeeded, _):
            let count = runs.savedCount
            return (count == 0 ? "Finished. Nothing was saved: add a Save node to keep results in the Gallery."
                    : "Finished. \(count == 1 ? "1 result" : "\(count) results") saved to the Gallery.", .success)
        case .finished(.cancelled, _):
            return ("Stopped. Results saved before stopping are in the Gallery.", .info)
        case .finished(_, let message):
            return (message ?? "The run failed.", .failure)
        case .idle:
            return nil
        }
    }

    private var lastRunRanOutOfMemory: Bool {
        guard case .finished(.failed, let message?) = runs.state, showsRun else { return false }
        return message.contains(GenerationError.outOfMemory.localizedDescription)
    }

    // MARK: Footer

    private var runBar: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            if let status = runStatus {
                HStack(alignment: .firstTextBaseline) {
                    StatusNotice(text: status.text, tone: status.tone)
                    Spacer(minLength: 4)
                    if !runs.isRunning {
                        Button("Dismiss") { runs.dismiss() }.buttonStyle(.borderless).font(.caption)
                    }
                }
                if runs.isRunning, let snapshot = runs.snapshot, snapshot != editor.document {
                    Text("Changed since this run started; the run uses the workflow as it was.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if lastRunRanOutOfMemory {
                    Button("Free Memory and Run Again", action: freeMemoryAndRun)
                }
            } else if let check {
                StatusNotice(text: check.summary, tone: check.report.canRun && check.failure == nil ? .success : .failure)
            } else if let blocker = runBlocker {
                StatusNotice(text: blocker, tone: editor.document.nodes.isEmpty ? .info : .caution)
            } else if let warning = editor.report.warnings.first {
                StatusNotice(text: warning.message, tone: .info)
            } else {
                Text("\(editor.document.nodes.count) nodes \u{00B7} \(editor.document.edges.count) connections")
                    .font(StudioTokens.Typography.metadata).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack(spacing: StudioTokens.Space.xs) {
                Button {
                    runCheck()
                } label: {
                    Label(checking ? "Checking\u{2026}" : "Check", systemImage: "checkmark.seal")
                }
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(editor.document.nodes.isEmpty || checking || runs.isRunning)
                .help("Check the workflow and show the order it runs in, without running models (\u{21E7}\u{2318}\u{21A9})")

                if runs.isRunning && runs.workflowID == editor.document.id {
                    Button(role: .destructive) {
                        runs.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop the run (\u{2318}.). Results already saved stay in the Gallery.")
                } else {
                    Button {
                        startRun()
                    } label: {
                        Label("Run", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(runBlocker != nil || runs.isRunning)
                    .help(runBlocker ?? "Run the workflow on this Mac (\u{2318}\u{21A9})")
                }
            }
        }
        .padding(StudioTokens.Space.m)
    }

    private func runCheck() {
        checking = true
        runs.dismiss()
        Task {
            check = await WorkflowCheck.run(editor.document, registry: editor.registry, catalog: session.catalog(),
                                            workflowFolder: editor.fileURL?.deletingLastPathComponent())
            checking = false
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                if editor.isDirty { confirmClose = true } else { session.close() }
            } label: {
                Label("All Workflows", systemImage: "chevron.backward")
            }
            .help("Back to all workflows")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { pending = nil; showingPalette = true } label: { Label("Add Node", systemImage: "plus") }
                .help("Add a node (Space)")
            Button { undoManager?.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(!(undoManager?.canUndo ?? false))
                .help(undoManager?.undoMenuItemTitle ?? "Undo")
            Button { undoManager?.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .disabled(!(undoManager?.canRedo ?? false))
                .help(undoManager?.redoMenuItemTitle ?? "Redo")
            Menu {
                Button("Zoom to Fit") { fit() }.keyboardShortcut("0", modifiers: .command)
                Button("Zoom In") { editor.viewport.zoom(by: 1.25, around: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Zoom Out") { editor.viewport.zoom(by: 0.8, around: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)) }
                    .keyboardShortcut("-", modifiers: .command)
                Divider()
                Toggle("Show Minimap", isOn: $showMinimap)
            } label: {
                Label("View", systemImage: "viewfinder")
            }
            .help("Zoom and minimap")
            Menu {
                Button("Tidy Up") { editor.tidyUp(); fit() }
                Button("Group Selection") { editor.groupSelection() }.keyboardShortcut("g", modifiers: .command)
                    .disabled(editor.selection.isEmpty)
                Button("Duplicate") { editor.duplicateSelection() }.keyboardShortcut("d", modifiers: .command)
                    .disabled(editor.selection.isEmpty)
                Divider()
                ForEach(editor.document.groups) { group in
                    Menu(group.title) {
                        Button("Select Members") { editor.selection = Set(group.nodes) }
                        Button("Ungroup") { editor.ungroup(group.id) }
                    }
                }
            } label: {
                Label("Arrange", systemImage: "square.grid.3x1.below.line.grid.1x2")
            }
            .help("Tidy up, group and duplicate")
            Button { session.save() } label: { Label("Save", systemImage: "square.and.arrow.down") }
                .keyboardShortcut("s", modifiers: .command)
                .help(editor.fileURL == nil ? "Save to your workflows folder (\u{2318}S)" : "Save (\u{2318}S)")
        }
    }

    private func fit() {
        let bounds = editor.geometry.bounds(of: editor.document.nodes)
        guard !bounds.isNull else { return }
        editor.viewport.fit(bounds, in: canvasSize)
    }

    // MARK: Models

    private var modelOptions: [WorkflowModelOption] {
        appState.library.models.compactMap(RunnableModel.init).map { model in
            let profile = model.profile
            let addOn = model.isLoRA || profile.category.isAddOn
            let support: BackendSupport = addOn ? .supported : appState.imageBackend.support(for: model)
            let estimate = addOn ? nil : MemoryEstimator.estimate(
                variant: model.variant, architecture: model.architecture, mediaKind: model.mediaKind,
                settings: .defaults(for: model.architecture, mediaKind: model.mediaKind, modelName: model.name))
            return WorkflowModelOption(id: model.id, name: model.name, mediaKind: model.mediaKind, architecture: model.architecture,
                                       isLoRA: model.isLoRA, support: support, estimate: estimate, category: profile.category,
                                       baseArchitecture: model.isLoRA ? model.loraBase : profile.baseArchitecture, summary: profile.summary)
        }
    }
}
