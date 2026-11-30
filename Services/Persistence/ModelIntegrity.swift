import CryptoKit
import Foundation

/// Whether an installed model's files are still there and unchanged (spec §8: verification and
/// file integrity). The quick check compares existence and sizes; Verify Files re-hashes the files
/// whose SHA-256 the source published. Nothing here deletes or changes files.
nonisolated enum ModelIntegrity {
    enum Status: Equatable, Sendable {
        case ok
        /// The model's folder is gone; `volume` names an external drive that isn't connected.
        case folderMissing(volume: String?)
        case filesMissing([String])
        case sizeMismatch([String])

        var isProblem: Bool { self != .ok }

        var title: String {
            switch self {
            case .ok: return "Files OK"
            case .folderMissing(let volume?): return "Drive \u{201C}\(volume)\u{201D} not connected"
            case .folderMissing: return "Files missing"
            case .filesMissing: return "Files missing"
            case .sizeMismatch: return "Files changed"
            }
        }

        var message: String {
            switch self {
            case .ok:
                return "All files are present."
            case .folderMissing(let volume?):
                return "This model is on the drive \u{201C}\(volume)\u{201D}, which isn\u{2019}t connected. Connect it to use the model."
            case .folderMissing:
                return "The model\u{2019}s folder can\u{2019}t be found. It may have been moved or deleted outside ModelForge."
            case .filesMissing(let files):
                return "\(files.count == 1 ? "A file is" : "\(files.count) files are") missing: \(files.prefix(3).joined(separator: ", "))\(files.count > 3 ? "\u{2026}" : ""). Download the model again to restore \(files.count == 1 ? "it" : "them")."
            case .sizeMismatch(let files):
                return "\(files.count == 1 ? "A file has" : "\(files.count) files have") a different size than when downloaded: \(files.prefix(3).joined(separator: ", ")). Run Verify Files, or download the model again."
            }
        }
    }

    /// Existence and sizes only: cheap enough to run for the whole Library when it opens.
    static func quickCheck(folder: URL, variant: WeightsVariant) -> Status {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return .folderMissing(volume: disconnectedVolume(folder)) }
        var missing: [String] = [], changed: [String] = []
        for file in variant.files {
            let url = folder.appendingPathComponent(file.path).resolvingSymlinksInPath()
            guard let attributes = try? fm.attributesOfItem(atPath: url.path) else { missing.append(file.fileName); continue }
            if file.sizeBytes > 0, let size = (attributes[.size] as? NSNumber)?.uint64Value, size != file.sizeBytes {
                changed.append(file.fileName)
            }
        }
        if !missing.isEmpty { return .filesMissing(missing) }
        if !changed.isEmpty { return .sizeMismatch(changed) }
        return .ok
    }

    /// "/Volumes/T7/…" when /Volumes/T7 isn't mounted: the drive's name.
    static func disconnectedVolume(_ folder: URL) -> String? {
        let parts = folder.standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return nil }
        let volume = parts[2]
        return FileManager.default.fileExists(atPath: "/Volumes/\(volume)") ? nil : volume
    }

    struct VerifyResult: Equatable, Sendable {
        /// Files whose hash was compared.
        var checked: Int
        /// Files whose contents differ from the published hash.
        var changed: [String]
        /// Files with no published hash (only their presence and size were checked).
        var withoutHash: Int
    }

    enum VerifyError: LocalizedError, Equatable {
        case cancelled
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: return "Verification was cancelled."
            case .unreadable(let file): return "\(file) can\u{2019}t be read."
            }
        }
    }

    /// Re-hashes every file with a published SHA-256. Slow for large models: run it off the main
    /// actor; `progress` gets 0…1 by bytes, `isCancelled` is polled between chunks.
    static func verify(folder: URL, variant: WeightsVariant, progress: (Double) -> Void = { _ in },
                       isCancelled: () -> Bool = { false }) throws -> VerifyResult {
        let hashed = variant.files.filter { $0.sha256 != nil }
        let total = max(1, hashed.reduce(UInt64(0)) { $0 + $1.sizeBytes })
        var done: UInt64 = 0
        var changed: [String] = []
        for file in hashed {
            let url = folder.appendingPathComponent(file.path).resolvingSymlinksInPath()
            guard let handle = try? FileHandle(forReadingFrom: url) else { throw VerifyError.unreadable(file.fileName) }
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                if isCancelled() { throw VerifyError.cancelled }
                let chunk = try autoreleasepool { try handle.read(upToCount: 8 << 20) ?? Data() }
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                done += UInt64(chunk.count)
                progress(min(1, Double(done) / Double(total)))
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if digest != file.sha256?.lowercased() { changed.append(file.fileName) }
        }
        progress(1)
        return VerifyResult(checked: hashed.count, changed: changed, withoutHash: variant.files.count - hashed.count)
    }
}

/// Which saved workflows use a model, so deleting it can say so first.
nonisolated enum WorkflowUsage {
    static func uses(_ document: WorkflowDocument, modelID: String, registry: NodeRegistry = .builtIn) -> Bool {
        document.nodes.contains { node in
            guard let definition = registry.definition(node.type) else { return false }
            return definition.parameters.contains { parameter in
                if case .model = parameter.kind { return node.parameters[parameter.id]?.stringValue == modelID }
                return false
            }
        }
    }

    /// Names of the workflows in `folder` that use the model.
    static func workflows(using modelID: String, in folder: URL) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == WorkflowFormat.fileExtension }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let document = try? WorkflowFormat.decode(data),
                  uses(document, modelID: modelID) else { return nil }
            return document.name
        }.sorted()
    }
}
