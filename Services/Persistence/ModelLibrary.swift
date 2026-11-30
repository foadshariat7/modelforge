import AppKit
import Foundation
import Observation
import SwiftData

/// The installed-model library: SwiftData records plus the files on disk.
@Observable
final class ModelLibrary {
    private(set) var models: [InstalledModel] = []
    @ObservationIgnored let context: ModelContext

    init(container: ModelContainer) {
        self.context = ModelContext(container)
        self.context.autosaveEnabled = true
        reload()
    }

    func reload() {
        let descriptor = FetchDescriptor<InstalledModel>(sortBy: [SortDescriptor(\.installedAt, order: .reverse)])
        models = (try? context.fetch(descriptor)) ?? []
    }

    var totalDiskBytes: Int64 { models.reduce(0) { $0 + $1.diskBytes } }

    /// Installed LoRAs (for the Image workspace's LoRA picker).
    var loras: [InstalledModel] { models.filter { $0.kind == .lora } }

    func model(id: String) -> InstalledModel? { models.first { $0.id == id } }

    func isInstalled(descriptorID: String, variantID: String) -> Bool {
        model(id: InstalledModelID.make(descriptorID: descriptorID, variantID: variantID)) != nil
    }

    /// Records a finished download (or replaces the record after an update).
    @discardableResult
    func install(_ request: DownloadRequest, diskBytes: Int64) throws -> InstalledModel {
        let id = request.installedID
        if let existing = model(id: id) {
            existing.update(descriptor: request.descriptor, variant: request.variant)
            existing.diskBytes = diskBytes
            existing.availableRevision = nil
            existing.localPath = request.destination.path
            try context.save()
            reload()
            return existing
        }
        let record = InstalledModel(
            id: id, kind: request.variant.isLoRA ? .lora : .model, descriptor: request.descriptor, variant: request.variant,
            architecture: request.architecture, localPath: request.destination.path, diskBytes: diskBytes
        )
        context.insert(record)
        try context.save()
        reload()
        return record
    }

    /// Whether removing `model` also moves its files to the Trash. Linked local
    /// models (added "in place") keep their files.
    static func removesFiles(_ model: InstalledModel) -> Bool {
        model.descriptor?.tags.contains(LocalModelImporter.linkedTag) != true && isSafeToTrash(model.folderURL)
    }

    /// Refuses folders that can't be a model's own folder (home, Downloads, a volume root…),
    /// as a last line of defence against deleting user files.
    nonisolated static func isSafeToTrash(_ folder: URL) -> Bool {
        let path = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let protected = Set(["/", "/Users", "/Volumes", "/Applications", "/System", "/Library", home]
            + ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", ".cache"].map { "\(home)/\($0)" })
        if protected.contains(path) { return false }
        // Volume roots ("/Volumes/Name").
        let parts = path.split(separator: "/")
        if parts.count <= 2 { return false }
        return true
    }

    /// Moves the model's folder to the Trash (recoverable) and forgets it.
    /// Linked local models are only forgotten; their files stay.
    func delete(_ model: InstalledModel) throws {
        let folder = model.folderURL
        let shared = models.contains { $0.id != model.id && $0.folderURL.standardizedFileURL.resolvingSymlinksInPath() == folder.standardizedFileURL.resolvingSymlinksInPath() }
        if !shared, Self.removesFiles(model), FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        }
        context.delete(model)
        try context.save()
        reload()
    }

    func markUsed(_ model: InstalledModel) {
        model.lastUsedAt = .now
        try? context.save()
    }

    func setAvailableRevision(_ revision: String?, for model: InstalledModel) {
        model.availableRevision = revision
        try? context.save()
        reload()
    }

    // MARK: Disk usage

    /// Bytes actually allocated on disk. Symlinks into the Hugging Face cache count as zero.
    nonisolated static func allocatedSize(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isSymbolicLinkKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
