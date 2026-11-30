import Foundation
import Observation
import SwiftData

/// Moves downloaded models to a new models folder (Phase 4, decision 4), one model at a time:
/// copy, check every file arrived with its size, switch the Library record, then move the old copy
/// to the Trash. A model that fails stays where it was. Linked models are never moved.
nonisolated enum ModelMoving {
    /// Where a model in `old` goes under `new`, keeping its path inside the models folder.
    /// Nil for models that aren't inside `old` (linked or elsewhere).
    static func destination(for folder: URL, from old: URL, to new: URL) -> URL? {
        let source = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let root = old.standardizedFileURL.resolvingSymlinksInPath().path
        guard source.hasPrefix(root + "/") else { return nil }
        return new.appendingPathComponent(String(source.dropFirst(root.count + 1)), isDirectory: true)
    }

    enum MoveError: LocalizedError, Equatable {
        case destinationExists(String)
        case incomplete(String)
        var errorDescription: String? {
            switch self {
            case .destinationExists(let path): return "Something is already at \(path); the model was left where it was."
            case .incomplete(let detail): return "The copy wasn\u{2019}t complete (\(detail)); the model was left where it was."
            }
        }
    }

    /// Copies the folder and checks it. Doesn't touch the original.
    static func copyAndVerify(_ folder: URL, to destination: URL, variant: WeightsVariant) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw MoveError.destinationExists(destination.path) }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: folder, to: destination) // a clone on the same APFS volume
            let status = ModelIntegrity.quickCheck(folder: destination, variant: variant)
            guard status == .ok else { throw MoveError.incomplete(status.title) }
        } catch {
            try? fm.removeItem(at: destination) // only the partial copy
            throw error
        }
    }
}

@MainActor
@Observable
final class ModelMover {
    struct Progress: Equatable {
        var done: Int
        var total: Int
        var current: String?
    }

    private(set) var progress: Progress?
    private(set) var lastResult: String?

    @ObservationIgnored private let library: ModelLibrary
    /// Sends a replaced copy to the Trash (tests delete instead, so they never fill the real Trash).
    @ObservationIgnored var trash: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    init(library: ModelLibrary) { self.library = library }

    /// Downloaded models inside `old` (what "Move Existing Models" would move).
    func movable(from old: URL) -> [InstalledModel] {
        library.models.filter { model in
            ModelLibrary.removesFiles(model) && ModelMoving.destination(for: model.folderURL, from: old, to: old) != nil
                && FileManager.default.fileExists(atPath: model.folderURL.path)
        }
    }

    func moveAll(from old: URL, to new: URL) async {
        guard progress == nil else { return }
        let models = movable(from: old)
        progress = Progress(done: 0, total: models.count)
        var moved = 0
        var failures: [String] = []
        for model in models {
            let name = model.descriptor?.name ?? model.id
            progress?.current = name
            guard let variant = model.variant, let destination = ModelMoving.destination(for: model.folderURL, from: old, to: new) else { continue }
            let source = model.folderURL
            do {
                try await Task.detached(priority: .utility) { try ModelMoving.copyAndVerify(source, to: destination, variant: variant) }.value
                model.localPath = destination.path
                try library.context.save()
                // The copy is in place and recorded: the old one goes to the Trash (restorable).
                if ModelLibrary.isSafeToTrash(source) { trash(source) }
                moved += 1
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
            }
            progress?.done += 1
        }
        library.reload()
        progress = nil
        lastResult = failures.isEmpty
            ? "Moved \(moved) model\(moved == 1 ? "" : "s"). The old copies are in the Trash."
            : "Moved \(moved) of \(models.count). " + failures.joined(separator: " ")
    }
}
