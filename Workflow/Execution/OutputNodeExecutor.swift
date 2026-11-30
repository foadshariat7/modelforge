import Foundation

/// Runs Save Image, Save Video and Save Audio: copies the generated files out of the run folder
/// into the Gallery's folder and adds their records, tagged with the workflow run. Nothing else
/// in a workflow reaches the Gallery.
@MainActor
final class OutputNodeExecutor: NodeExecutionBackend {
    let id = "gallery"
    static let handled: Set<NodeTypeID> = [BuiltInNodes.saveImage, BuiltInNodes.saveVideo, BuiltInNodes.saveAudio,
                                           BuiltInNodes.exportGIF, BuiltInNodes.extractFrames]

    private let gallery: GalleryStore
    private let destination: () -> URL
    var context: WorkflowRunContext?

    init(gallery: GalleryStore, destination: @escaping () -> URL) {
        self.gallery = gallery
        self.destination = destination
    }

    func canExecute(_ definition: NodeDefinition) -> Bool { Self.handled.contains(definition.id) }

    func execute(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        if invocation.node.type == BuiltInNodes.exportGIF || invocation.node.type == BuiltInNodes.extractFrames {
            return try await export(invocation, progress: progress)
        }
        guard let port = invocation.definition.inputs.first, case .media(let files, _)? = invocation.inputs[port.id], !files.isEmpty else {
            throw NodeExecutionError.message("Connect a result to save.")
        }
        guard let context else { throw NodeExecutionError.message("Saving needs a workflow run.") }
        // Group the files by the generation that made them (one record can hold several images).
        var groups: [(GenerationRecord, [URL])] = []
        for file in files {
            guard let record = context.record(for: file) else {
                throw NodeExecutionError.message("\(invocation.definition.displayName) keeps generated results. \(file.lastPathComponent) comes straight from a file, so there\u{2019}s nothing new to add to the Gallery.")
            }
            if let index = groups.firstIndex(where: { $0.0 === record }) { groups[index].1.append(file) } else { groups.append((record, [file])) }
        }

        let folder = destination()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = sanitized(invocation.string("prefix") ?? "")
        var saved: [UUID] = []
        for (record, files) in groups {
            if record.workflowRunID != nil {
                // A second Save node on the same result: it's in the Gallery already.
                saved.append(record.id)
                continue
            }
            var copies: [String] = []
            for file in files {
                let target = unique(folder.appendingPathComponent(prefix.isEmpty ? file.lastPathComponent : "\(prefix) \(file.lastPathComponent)"))
                try FileManager.default.copyItem(at: file, to: target)
                copies.append(target.path)
            }
            record.filePaths = copies
            record.workflowID = context.workflowID
            record.workflowRevision = context.workflowRevision
            record.workflowRunID = context.recordID
            record.workflowNodeID = invocation.node.id.rawValue
            do {
                try gallery.add(record)
            } catch {
                record.workflowRunID = nil
                throw NodeExecutionError.message("The result couldn\u{2019}t be added to the Gallery (\(error.localizedDescription)). Its files are in \(folder.path).")
            }
            saved.append(record.id)
        }
        context.saved[invocation.node.id, default: []].append(contentsOf: saved)
        return [:]
    }

    /// Export GIF and Extract Frames (Phase 6): new files in the Gallery folder's Exports folder;
    /// the clip itself is never changed.
    private func export(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        guard case .media(let clips, .video)? = invocation.inputs["video"], !clips.isEmpty else { throw NodeExecutionError.message("Connect a clip.") }
        let folder = destination().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var written: [URL] = []
        for clip in clips {
            let stem = clip.deletingPathExtension().lastPathComponent
            if invocation.node.type == BuiltInNodes.exportGIF {
                progress(.status("Making the GIF"))
                let target = unique(folder.appendingPathComponent(stem).appendingPathExtension("gif"))
                let options = VideoFrames.GIFOptions(width: Int(invocation.number("width") ?? 480), fps: invocation.number("fps") ?? 12)
                written.append(try await VideoFrames.exportGIF(clip, to: target, options: options))
            } else {
                progress(.status("Extracting frames"))
                let target = unique(folder.appendingPathComponent("\(stem) frames"))
                written += try await VideoFrames.extractFrames(clip, to: target, every: Int(invocation.number("every") ?? 1))
            }
        }
        context?.producedFiles[invocation.node.id] = written
        return [:]
    }

    func release(_ handles: [ValueHandle]) async {}
    func cancel() {}

    private func sanitized(_ prefix: String) -> String {
        prefix.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    private func unique(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        for n in 2... {
            let next = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            if !FileManager.default.fileExists(atPath: next.path) { return next }
        }
        return url
    }
}

/// Run folders hold a run's intermediate files: `~/Library/Caches/ModelForge/WorkflowRuns/<run>`.
/// Saved results are copied out before a folder is removed, so removing one never loses anything
/// in the Gallery.
nonisolated enum RunFolders {
    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/WorkflowRuns", isDirectory: true)
    }

    /// Removes run folders last changed more than `age` ago (called at launch).
    static func removeOld(in root: URL = root, olderThan age: TimeInterval = 7 * 24 * 3600, now: Date = .now) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: folder) }
        }
    }

    static func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
    }
}
