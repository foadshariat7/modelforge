import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Workflows destination: the browser, or the open workflow's editor.
struct WorkflowStudioView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let session = appState.workflowSession
        Group {
            if let editor = session.editor {
                WorkflowEditorView(session: session, editor: editor)
                    .id(ObjectIdentifier(editor))
            } else {
                WorkflowBrowserView(session: session)
            }
        }
        .alert("Workflow", isPresented: Binding(get: { session.errorMessage != nil }, set: { if !$0 { session.errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(session.errorMessage ?? "")
        }
    }
}

/// Your saved workflows, starter templates and unsaved work to recover.
struct WorkflowBrowserView: View {
    @Environment(AppState.self) private var appState
    @Bindable var session: WorkflowSession
    @State private var renaming: URL?
    @State private var newName = ""
    @State private var pendingTrash: URL?
    @State private var showingImporter = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: StudioTokens.Space.l) {
                    if !session.recoverable.isEmpty { recovery }
                    templates
                    yourWorkflows
                }
                .frame(width: min(900, max(proxy.size.width - 2 * StudioTokens.Space.l, 200)), alignment: .leading)
                .padding(StudioTokens.Space.l)
                .frame(width: proxy.size.width)
                // The detail area extends under the floating sidebar; apply that inset once, here.
                .padding(.leading, proxy.safeAreaInsets.leading)
            }
            .ignoresSafeArea(.container, edges: .horizontal)
        }
        .background(StudioTheme.canvas)
        .navigationTitle("Workflows")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { session.newWorkflow() } label: { Label("New Workflow", systemImage: "plus") }
                    .help("Start an empty workflow")
                Button { showingImporter = true } label: { Label("Open", systemImage: "folder") }
                    .help("Open a workflow file")
                Button { NSWorkspace.shared.open(folderForFinder) } label: { Label("Show Folder", systemImage: "arrow.up.forward.app") }
                    .help("Show your workflows folder in Finder")
            }
        }
        .onAppear { session.refresh() }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [WorkflowFileType.type, .json]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                session.open(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
        .alert("Rename Workflow", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let url = renaming { session.rename(url, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Move \u{201C}\(pendingTrash.map(session.name(of:)) ?? "")\u{201D} to the Trash?",
                            isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }),
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { if let url = pendingTrash { session.moveToTrash(url) } }
        } message: {
            Text("You can restore it from the Trash until you empty it.")
        }
    }

    private var folderForFinder: URL {
        let folder = appState.settings.workflowsDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            StudioSectionHeading(title: "Unsaved changes", subtitle: "Left open when ModelForge quit unexpectedly.")
            ForEach(session.recoverable) { document in
                HStack {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text(document.name).font(.body.weight(.medium))
                        Text("\(document.nodes.count) nodes \u{00B7} edited \(document.metadata.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Recover") { session.recover(document) }.buttonStyle(.borderedProminent)
                    Button("Discard") { session.discardRecovery(document) }
                }
                .padding(StudioTokens.Space.s)
                .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: StudioTokens.tileRadius))
            }
        }
    }

    private var templates: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            StudioSectionHeading(title: "Start from a template", subtitle: "Small graphs you can change. Choose a model in the Load Model node.")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: StudioTokens.Space.s)], spacing: StudioTokens.Space.s) {
                ForEach(WorkflowTemplate.allCases) { template in
                    Button { session.newWorkflow(from: template) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: template.symbol).font(.title3).foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(template.title).font(.body.weight(.semibold))
                            Text(template.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
                        .padding(StudioTokens.Space.s)
                        .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: StudioTokens.tileRadius))
                        .overlay(RoundedRectangle(cornerRadius: StudioTokens.tileRadius).stroke(Color.primary.opacity(0.1)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New workflow from template: \(template.title)")
                }
            }
        }
    }

    private var yourWorkflows: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            StudioSectionHeading(title: "Your workflows")
            Text((appState.settings.workflowsDirectory.path as NSString).abbreviatingWithTildeInPath)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if session.files.isEmpty {
                Text("No saved workflows yet. Start from a template or a new workflow, then save with \u{2318}S.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.vertical, StudioTokens.Space.s)
            } else {
                VStack(spacing: 0) {
                    ForEach(session.files, id: \.self) { url in
                        row(url)
                        if url != session.files.last { Divider() }
                    }
                }
                .background(StudioTheme.panel, in: RoundedRectangle(cornerRadius: StudioTokens.tileRadius))
            }
        }
    }

    private func row(_ url: URL) -> some View {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
        return HStack {
            Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name(of: url)).font(.body.weight(.medium))
                Text(modified.map { "Edited \($0.formatted(date: .abbreviated, time: .shortened))" } ?? url.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open") { session.open(url) }
            Menu {
                Button("Duplicate") { session.duplicate(url) }
                Button("Rename\u{2026}") { newName = session.name(of: url); renaming = url }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Divider()
                Button("Move to Trash\u{2026}", role: .destructive) { pendingTrash = url }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More actions for \(session.name(of: url))")
        }
        .padding(.horizontal, StudioTokens.Space.s)
        .padding(.vertical, StudioTokens.Space.xs)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { session.open(url) }
    }
}

/// The `.mfworkflow` file type (declared in Info.plist so Finder opens workflows in ModelForge).
enum WorkflowFileType {
    static let identifier = "app.modelforge.workflow"
    static var type: UTType { UTType(identifier) ?? UTType(filenameExtension: WorkflowFormat.fileExtension, conformingTo: .json) ?? .json }
}
