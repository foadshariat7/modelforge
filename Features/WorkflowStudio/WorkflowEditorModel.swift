import AppKit
import Foundation
import Observation

/// State of one open workflow in the editor: the document, selection, viewport, validation and
/// undo. Every edit goes through `perform` (or a begin/end pair for drags), so each user action is
/// exactly one undo step in the Edit menu, and the validation report always matches the document.
@MainActor
@Observable
final class WorkflowEditorModel {
    private(set) var document: WorkflowDocument
    /// Where the workflow is saved; nil until the first save.
    var fileURL: URL?
    private(set) var isDirty = false
    var selection: Set<NodeID> = []
    var selectedEdge: UUID?
    var viewport = CanvasViewport()
    private(set) var report = ValidationReport(issues: [])
    /// The last refused connection, shown briefly on the canvas.
    var connectionMessage: String?

    let registry: NodeRegistry
    let geometry: CanvasGeometry
    /// Re-read on every validation, so Library changes are picked up.
    @ObservationIgnored var catalog: () -> (any WorkflowModelCatalog)? = { nil }
    /// The window's undo manager (set by the view); edits register their inverse here.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Called after every change, for autosave.
    @ObservationIgnored var onChange: () -> Void = {}

    /// The document before a drag started, so the whole drag is one undo step.
    @ObservationIgnored private var pendingSnapshot: (document: WorkflowDocument, name: String)?

    init(document: WorkflowDocument, fileURL: URL? = nil, registry: NodeRegistry = .builtIn) {
        self.document = document
        self.fileURL = fileURL
        self.registry = registry
        geometry = CanvasGeometry(registry: registry)
        revalidate()
    }

    // MARK: Changes and undo

    /// Applies one user action as one undo step.
    func perform(_ name: String, _ change: (inout WorkflowDocument) -> Void) {
        let before = document
        change(&document)
        guard document != before else { return }
        registerUndo(restoring: before, name: name)
        changed()
    }

    /// Starts a continuous change (dragging nodes); intermediate states aren't undo steps.
    func beginChange(_ name: String) {
        if pendingSnapshot == nil { pendingSnapshot = (document, name) }
    }

    /// Updates the document during a continuous change, without an undo step.
    func updateChange(_ change: (inout WorkflowDocument) -> Void) {
        change(&document)
    }

    /// Ends a continuous change, registering one undo step if anything changed.
    func endChange() {
        guard let pending = pendingSnapshot else { return }
        pendingSnapshot = nil
        guard document != pending.document else { return }
        registerUndo(restoring: pending.document, name: pending.name)
        changed()
    }

    private func registerUndo(restoring previous: WorkflowDocument, name: String) {
        guard let undoManager else { return }
        let grouped = !undoManager.groupsByEvent
        if grouped { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { model in model.restore(previous, name: name) }
        undoManager.setActionName(name)
        if grouped { undoManager.endUndoGrouping() }
    }

    /// Undo and redo: swaps documents and registers the opposite step.
    private func restore(_ previous: WorkflowDocument, name: String) {
        let current = document
        document = previous
        let ids = Set(document.nodes.map(\.id))
        selection.formIntersection(ids)
        if let edge = selectedEdge, !document.edges.contains(where: { $0.id == edge }) { selectedEdge = nil }
        registerUndo(restoring: current, name: name)
        changed()
    }

    private func changed() {
        isDirty = true
        revalidate()
        onChange()
    }

    func revalidate() {
        report = WorkflowValidator(registry: registry, catalog: catalog()).validate(document)
    }

    /// Marks the document as changed without an undo step (a recovered autosave).
    func markDirty() { isDirty = true }

    /// After a save: the document on disk matches (revision and dates come back from the store).
    func markSaved(_ saved: WorkflowDocument, at url: URL) {
        document = saved
        fileURL = url
        isDirty = false
    }

    // MARK: Editing

    @discardableResult
    func addNode(_ type: NodeTypeID, at position: CanvasPoint) -> NodeID {
        var id = NodeID()
        perform("Add \(registry.definition(type)?.displayName ?? "Node")") { id = $0.addNode(type, at: CanvasGeometry.snapped(position), registry: registry) }
        selection = [id]
        selectedEdge = nil
        return id
    }

    func deleteSelection() {
        if !selection.isEmpty {
            let ids = selection
            perform(ids.count == 1 ? "Delete Node" : "Delete \(ids.count) Nodes") { $0.removeNodes(ids) }
            selection = []
        } else if let edge = selectedEdge {
            perform("Delete Connection") { $0.disconnect([edge]) }
            selectedEdge = nil
        }
    }

    /// Connects an output to an input; a refused connection leaves a message instead.
    @discardableResult
    func connect(_ output: PortRef, _ input: PortRef) -> Bool {
        if let refusal = document.connectionRefusal(from: output, to: input, registry: registry) {
            connectionMessage = refusal.message
            return false
        }
        perform("Connect") { try? $0.connect(from: output, to: input, registry: registry) }
        connectionMessage = nil
        return true
    }

    func disconnect(_ edge: UUID) {
        perform("Delete Connection") { $0.disconnect([edge]) }
        if selectedEdge == edge { selectedEdge = nil }
    }

    func setParameter(_ id: String, of node: NodeID, to value: ParameterValue?) {
        let name = registry.definition(document.node(node)?.type ?? "")?.parameter(id)?.name ?? "Setting"
        perform("Change \(name)") { $0.setParameter(id, of: node, to: value) }
    }

    func setTitle(_ title: String?, of node: NodeID) {
        perform("Rename Node") { $0.setTitle(title, of: node) }
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        perform("Rename Workflow") { $0.name = trimmed }
    }

    func setNotes(_ notes: String) {
        perform("Edit Notes") { $0.metadata.notes = notes }
    }

    func nudgeSelection(_ dx: Double, _ dy: Double) {
        let ids = selection
        guard !ids.isEmpty else { return }
        perform("Move") { $0.moveNodes(ids, by: dx, dy) }
    }

    func groupSelection() {
        let ids = selection
        guard ids.count > 0 else { return }
        perform("Group") { $0.group(ids, title: "Group") }
    }

    func ungroup(_ id: UUID) { perform("Ungroup") { $0.ungroup(id) } }

    func setGroupCollapsed(_ id: UUID, _ collapsed: Bool) {
        perform(collapsed ? "Collapse Group" : "Expand Group") { $0.setGroupCollapsed(id, collapsed) }
    }

    func renameGroup(_ id: UUID, _ title: String) {
        perform("Rename Group") { doc in
            if let index = doc.groups.firstIndex(where: { $0.id == id }) { doc.groups[index].title = title }
        }
    }

    func align(_ alignment: CanvasGeometry.Alignment) {
        let nodes = document.nodes.filter { selection.contains($0.id) }
        let positions = geometry.aligned(nodes, alignment)
        perform("Align") { $0.setPositions(positions) }
    }

    /// Arranges the whole graph in columns by depth.
    func tidyUp() {
        let positions = geometry.tidyPositions(for: document)
        perform("Tidy Up") { $0.setPositions(positions) }
    }

    func selectAll() {
        selection = Set(document.nodes.map(\.id))
        selectedEdge = nil
    }

    // MARK: Clipboard

    func copySelection(to pasteboard: NSPasteboard = .general) {
        guard !selection.isEmpty, let data = try? JSONEncoder().encode(document.copy(selection)) else { return }
        pasteboard.clearContents()
        pasteboard.setData(data, forType: NSPasteboard.PasteboardType(WorkflowClipboard.pasteboardType))
    }

    func cutSelection(to pasteboard: NSPasteboard = .general) {
        copySelection(to: pasteboard)
        deleteSelection()
    }

    var canPaste: Bool {
        NSPasteboard.general.data(forType: NSPasteboard.PasteboardType(WorkflowClipboard.pasteboardType)) != nil
    }

    func paste(from pasteboard: NSPasteboard = .general) {
        guard let data = pasteboard.data(forType: NSPasteboard.PasteboardType(WorkflowClipboard.pasteboardType)),
              let clipboard = try? JSONDecoder().decode(WorkflowClipboard.self, from: data),
              clipboard.formatVersion <= WorkflowDocument.currentFormatVersion else { return }
        var added: [NodeID] = []
        perform(clipboard.nodes.count == 1 ? "Paste Node" : "Paste \(clipboard.nodes.count) Nodes") {
            added = $0.paste(clipboard, offset: CanvasPoint(x: 40, y: 40))
        }
        selection = Set(added)
        selectedEdge = nil
    }

    func duplicateSelection() {
        guard !selection.isEmpty else { return }
        let clipboard = document.copy(selection)
        var added: [NodeID] = []
        perform("Duplicate") { added = $0.paste(clipboard, offset: CanvasPoint(x: 40, y: 40)) }
        selection = Set(added)
    }

    // MARK: Queries

    func definition(of node: WorkflowNode) -> NodeDefinition? { registry.definition(node.type) }

    func issues(for node: NodeID) -> [ValidationIssue] { report.issues(for: node) }

    var selectedNode: WorkflowNode? {
        selection.count == 1 ? selection.first.flatMap(document.node) : nil
    }
}
