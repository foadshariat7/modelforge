import Foundation
import Observation

/// Workflow Studio's file handling: which workflow is open, new/open/save/duplicate/rename/trash,
/// autosave while editing, and recovery after a crash. Lives in AppState, so the open workflow
/// survives switching to another screen.
@MainActor
@Observable
final class WorkflowSession {
    private(set) var editor: WorkflowEditorModel?
    /// Workflow files in the folder, newest first (refreshed on demand).
    private(set) var files: [URL] = []
    /// Autosaved workflows left by a crash or forced quit, offered for recovery.
    private(set) var recoverable: [WorkflowDocument] = []
    var errorMessage: String?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let autosaveFolder: URL?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    /// How long after the last edit an autosave is written.
    @ObservationIgnored var autosaveDelay: Duration = .seconds(3)
    /// Supplies the model catalog for validation (the Library, with the engine's support verdicts).
    @ObservationIgnored var catalog: () -> (any WorkflowModelCatalog)? = { nil }
    @ObservationIgnored var appVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    init(settings: AppSettings, autosaveFolder: URL? = nil) {
        self.settings = settings
        self.autosaveFolder = autosaveFolder
    }

    var store: WorkflowStore {
        if let autosaveFolder { return WorkflowStore(folder: settings.workflowsDirectory, autosaveFolder: autosaveFolder) }
        return .standard(folder: settings.workflowsDirectory)
    }

    func refresh() {
        files = store.list()
        let open = editor?.document.id
        recoverable = store.recoverable().filter { $0.id != open }
    }

    // MARK: Opening

    func newWorkflow(from template: WorkflowTemplate? = nil) {
        let document = template?.document() ?? WorkflowDocument(name: "Untitled Workflow")
        attach(WorkflowEditorModel(document: document))
    }

    func open(_ url: URL) {
        do {
            let document = try store.load(url)
            attach(WorkflowEditorModel(document: document, fileURL: url))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Reopens an autosaved copy as unsaved changes (the user decides whether to save it).
    func recover(_ document: WorkflowDocument) {
        let url = files.first { (try? store.load($0).id) == document.id }
        let editor = WorkflowEditorModel(document: document, fileURL: url)
        attach(editor)
        editor.markDirtyForRecovery()
        recoverable.removeAll { $0.id == document.id }
    }

    /// Opens the workflow exactly as a run used it, as a new unsaved copy (the file may have
    /// changed since). The open workflow is closed first; unsaved changes stay recoverable.
    func openRunSnapshot(_ run: WorkflowRunRecord) {
        guard var document = run.snapshot else {
            errorMessage = "This run\u{2019}s copy of the workflow can\u{2019}t be read."
            return
        }
        close()
        document.id = UUID()
        document.name = "\(run.workflowName) (run of \(run.startedAt.formatted(date: .abbreviated, time: .shortened)))"
        let editor = WorkflowEditorModel(document: document)
        attach(editor)
        editor.markDirtyForRecovery()
    }

    /// Opens a workflow made elsewhere (Open as Workflow) as a new, unsaved document.
    func openNew(_ document: WorkflowDocument) {
        close()
        let editor = WorkflowEditorModel(document: document)
        attach(editor)
        editor.markDirtyForRecovery()
    }

    func discardRecovery(_ document: WorkflowDocument) {
        store.discardAutosave(document.id)
        recoverable.removeAll { $0.id == document.id }
    }

    private func attach(_ editor: WorkflowEditorModel) {
        editor.catalog = catalog
        editor.revalidate()
        editor.onChange = { [weak self] in self?.scheduleAutosave() }
        self.editor = editor
    }

    // MARK: Saving

    /// Saves to the workflow's file, or a new uniquely named file the first time.
    @discardableResult
    func save() -> Bool {
        guard let editor else { return false }
        autosaveTask?.cancel()
        var document = editor.document
        do {
            let url = try store.save(&document, to: editor.fileURL, appVersion: appVersion)
            editor.markSaved(document, at: url)
            refresh()
            return true
        } catch {
            errorMessage = "Couldn\u{2019}t save the workflow: \(error.localizedDescription)"
            return false
        }
    }

    /// Closes the open workflow. With `discardChanges` (the user chose Don't Save) its autosave is
    /// deleted; otherwise unsaved changes are kept in the autosave and offered for recovery.
    func close(discardChanges: Bool = false) {
        autosaveTask?.cancel()
        if let editor {
            if discardChanges || !editor.isDirty { store.discardAutosave(editor.document.id) }
            else { try? store.autosave(editor.document) }
        }
        editor = nil
        refresh()
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        let delay = autosaveDelay
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.autosaveNow()
        }
    }

    /// Writes the autosave copy now (also on navigation and quit).
    func autosaveNow() {
        guard let editor, editor.isDirty else { return }
        try? store.autosave(editor.document)
    }

    // MARK: Managing files

    func duplicate(_ url: URL) {
        do {
            _ = try store.duplicate(store.load(url))
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Renames the workflow inside the file and the file itself (never overwriting another file).
    func rename(_ url: URL, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            var document = try store.load(url)
            document.name = trimmed
            let destination = store.uniqueURL(for: trimmed)
            try store.save(&document, to: destination, appVersion: appVersion)
            if !Self.same(destination, url) { try FileManager.default.removeItem(at: url) }
            if let open = editor?.fileURL, Self.same(open, url) { editor?.markSaved(document, at: destination) }
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Moves a workflow file to the Trash (restorable from there).
    func moveToTrash(_ url: URL) {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            if let open = editor?.fileURL, Self.same(open, url) { editor?.fileURL = nil }
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Same file, however the path is spelled (e.g. /var vs /private/var).
    /// The folder is resolved (it exists); the file may already be gone, as after a rename.
    static func same(_ a: URL, _ b: URL) -> Bool {
        func key(_ url: URL) -> String {
            let standard = url.standardizedFileURL
            return standard.deletingLastPathComponent().resolvingSymlinksInPath().path + "/" + standard.lastPathComponent
        }
        return key(a) == key(b)
    }

    func name(of url: URL) -> String {
        (try? store.load(url).name) ?? url.deletingPathExtension().lastPathComponent
    }
}

extension WorkflowEditorModel {
    /// A recovered autosave isn't on disk yet: show it as unsaved.
    func markDirtyForRecovery() { markDirty() }
}
