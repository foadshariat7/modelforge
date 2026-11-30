import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Actions shared by the Gallery grid, its inspector, and the workspaces' history.
struct GalleryActions: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    let records: [GenerationRecord]
    var onDelete: ([GenerationRecord]) -> Void = { _ in }

    var body: some View {
        if records.count == 1, let record = records.first {
            Button("Reuse Settings") { GalleryCommands.reuse(record, appState: appState, navigate: navigate) }
                .disabled(record.imageRequest == nil && record.audioRequest == nil && record.videoRequest == nil)
            if record.kind == .image {
                Button("Animate in Video") { GalleryCommands.animate(record, appState: appState, navigate: navigate) }
            }
            if record.kind == .video, let file = record.existingFiles.first {
                Button("Restyle in Video") { GalleryCommands.restyle(file, prompt: record.prompt, appState: appState, navigate: navigate) }
                Button("Export GIF\u{2026}") { GalleryCommands.exportGIF(file) }
                Button("Extract Frames\u{2026}") { GalleryCommands.extractFrames(file) }
            }
            Divider()
        }
        Button(GalleryCommands.copyTitle(records)) { GalleryCommands.copyFiles(records) }
            .disabled(records.allSatisfy(\.isMissing))
        Button(records.count == 1 ? "Copy Prompt" : "Copy \(records.count) Prompts") { GalleryCommands.copyPrompts(records) }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(records.flatMap(\.existingFiles)) }
        Button(records.count == 1 ? "Export\u{2026}" : "Export \(records.count) Items\u{2026}") { GalleryCommands.export(records) }
        Divider()
        Button("Move to Trash\u{2026}", role: .destructive) { onDelete(records) }
    }
}

@MainActor
enum GalleryCommands {
    static func reuse(_ record: GenerationRecord, appState: AppState, navigate: NavigateAction) {
        if let request = record.imageRequest {
            appState.pendingImageReuse = (record.modelID, request, record.id)
            navigate(.image)
        } else if let request = record.audioRequest {
            appState.pendingAudioReuse = (record.modelID, request, record.id)
            navigate(.music)
        } else if let request = record.videoRequest {
            appState.pendingVideoReuse = (record.modelID, request, record.id)
            navigate(.video)
        }
    }

    /// Opens Workflow Studio with a workflow that makes this picture again (Phase 5).
    static func openAsWorkflow(_ record: GenerationRecord, appState: AppState, navigate: NavigateAction) {
        guard let request = record.imageRequest, let installed = appState.library.model(id: record.modelID),
              let model = RunnableModel(installed) else { return }
        appState.workflowSession.openNew(ImageGraph.workflow(for: request, model: model, name: workflowName(for: record.prompt)))
        navigate(.workflows)
    }

    static func canOpenAsWorkflow(_ record: GenerationRecord, appState: AppState) -> Bool {
        record.kind == .image && record.imageRequest != nil && appState.library.model(id: record.modelID) != nil
    }

    /// "Workflow: a lighthouse on a cliff…"
    static func workflowName(for prompt: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Picture Workflow" }
        return "Workflow: " + (trimmed.count > 40 ? String(trimmed.prefix(40)) + "\u{2026}" : trimmed)
    }

    /// Opens the Video workspace with this picture as the start image.
    static func animate(_ record: GenerationRecord, appState: AppState, navigate: NavigateAction) {
        guard let url = record.primaryFile else { return }
        appState.pendingVideoStartImage = (url, record.prompt)
        navigate(.video)
    }

    static func copyTitle(_ records: [GenerationRecord]) -> String {
        let files = records.flatMap(\.existingFiles).count
        return files <= 1 ? "Copy File" : "Copy \(files) Files"
    }

    /// Puts the files themselves on the clipboard, so they paste into Finder, Mail, Messages or
    /// another app. A single picture also goes on as image data, for apps that only take images.
    static func copyFiles(_ records: [GenerationRecord], to pasteboard: NSPasteboard = .general) {
        let files = records.flatMap(\.existingFiles)
        guard !files.isEmpty else { return }
        var objects: [NSPasteboardWriting] = files.map { $0 as NSURL }
        if files.count == 1, records.first?.kind == .image, let image = NSImage(contentsOf: files[0]) { objects.append(image) }
        pasteboard.clearContents()
        pasteboard.writeObjects(objects)
    }

    /// Prompts, one per line, in the order shown.
    static func copyPrompts(_ records: [GenerationRecord], to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(records.map(\.prompt).joined(separator: "\n"), forType: .string)
    }

    static func copy(_ record: GenerationRecord) {
        guard let url = record.primaryFile, let image = NSImage(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    /// One item: a save panel. Several: choose a folder; names stay unique.
    /// Opens the Video screen with this clip as the source for video to video (Phase 6).
    static func restyle(_ file: URL, prompt: String, appState: AppState, navigate: NavigateAction) {
        appState.pendingVideoSource = (file, prompt)
        navigate(.video)
    }

    /// Saves a looping GIF of the clip (480 px wide, 12 fps). The clip itself is never changed.
    static func exportGIF(_ file: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = VideoFrames.unusedURL(next: file, extension: "gif").lastPathComponent
        panel.allowedContentTypes = [.gif]
        panel.message = "A looping GIF, 480 pixels wide at 12 frames per second."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard destination.standardizedFileURL != file.standardizedFileURL else { return }
        Task {
            do {
                try? FileManager.default.removeItem(at: destination)
                try await VideoFrames.exportGIF(file, to: destination)
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch {
                showError("The GIF couldn\u{2019}t be made", error)
            }
        }
    }

    /// Writes every frame as a PNG into a new folder the person chooses.
    static func extractFrames(_ file: URL) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Extract"
        panel.message = "Choose where to put the frames. They go in a new folder named after the clip."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let folder = uniqueURL(parent.appendingPathComponent(file.deletingPathExtension().lastPathComponent + " frames"))
        Task {
            do {
                let files = try await VideoFrames.extractFrames(file, to: folder)
                NSWorkspace.shared.activateFileViewerSelecting(files.prefix(1).map { $0 })
            } catch {
                showError("The frames couldn\u{2019}t be extracted", error)
            }
        }
    }

    private static func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    static func export(_ records: [GenerationRecord]) {
        let files = records.flatMap(\.files).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        if files.count == 1, let file = files.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName(for: records[0], original: file)
            panel.allowedContentTypes = [UTType(filenameExtension: file.pathExtension) ?? .png]
            if panel.runModal() == .OK, let destination = panel.url {
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.copyItem(at: file, to: destination)
            }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = "Choose a folder for \(files.count) files."
            if panel.runModal() == .OK, let folder = panel.url {
                for file in files {
                    try? FileManager.default.copyItem(at: file, to: uniqueURL(folder.appendingPathComponent(file.lastPathComponent)))
                }
            }
        }
    }

    /// "a-cozy-cabin-in-a-snowy-1584778152.png"
    nonisolated static func suggestedName(for record: GenerationRecord, original: URL) -> String {
        let words = record.prompt.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(6)
            .joined(separator: "-")
        let stem = words.isEmpty ? original.deletingPathExtension().lastPathComponent : "\(words)-\(record.seed)"
        return "\(stem).\(original.pathExtension)"
    }

    nonisolated static func uniqueURL(_ url: URL) -> URL {
        var candidate = url
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) \(index).\(url.pathExtension)")
            index += 1
        }
        return candidate
    }
}
