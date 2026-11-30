import Foundation

/// Reading and writing `.mfworkflow` files (JSON). See docs/workflow-format.md.
nonisolated enum WorkflowFormat {
    static let fileExtension = "mfworkflow"

    enum Error: LocalizedError, Equatable {
        case newerFormat(Int)
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .newerFormat(let version):
                return "This workflow was saved by a newer version of ModelForge (format \(version)). Update ModelForge to open it."
            case .unreadable(let reason):
                return "This file isn\u{2019}t a workflow ModelForge can read (\(reason))."
            }
        }
    }

    /// ISO 8601 with milliseconds, e.g. 2026-11-29T21:14:03.512Z.
    nonisolated(unsafe) private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func encode(_ document: WorkflowDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(dateFormatter.string(from: date))
        }
        return try encoder.encode(document)
    }

    /// Decodes a file, upgrading older formats. Unknown fields are ignored, so files from slightly
    /// newer builds with extra (optional) information still open.
    static func decode(_ data: Data) throws -> WorkflowDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = dateFormatter.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date: \(text)"))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Error.unreadable("not JSON")
        }
        let version = object["formatVersion"] as? Int ?? 0
        if version > WorkflowDocument.currentFormatVersion { throw Error.newerFormat(version) }
        let upgraded = try upgrade(object, from: version)
        do {
            return try decoder.decode(WorkflowDocument.self, from: JSONSerialization.data(withJSONObject: upgraded))
        } catch {
            throw Error.unreadable(String(describing: error))
        }
    }

    /// One step per format version, applied in order. Version 1 is the first; add steps as
    /// `case 1: …` when version 2 exists, never change a released step.
    static func upgrade(_ object: [String: Any], from version: Int) throws -> [String: Any] {
        var object = object
        var current = version
        while current < WorkflowDocument.currentFormatVersion {
            switch current {
            case 0:
                // Pre-release drafts had no version field; their layout equals version 1.
                object["formatVersion"] = 1
            default:
                throw Error.unreadable("no upgrade from format \(current)")
            }
            current += 1
        }
        return object
    }
}

/// Saves workflows as files in a folder the user can see and choose, plus autosaves for recovery
/// in Application Support. Never overwrites another workflow: new names are made unique.
nonisolated struct WorkflowStore: Sendable {
    /// The user's workflows folder (Settings), created on first save.
    var folder: URL
    /// Autosave copies, one per open workflow, removed after a normal save or close.
    var autosaveFolder: URL

    static func standard(folder: URL) -> WorkflowStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return WorkflowStore(folder: folder, autosaveFolder: support.appendingPathComponent("ModelForge/Autosave", isDirectory: true))
    }

    /// The workflow files in the folder, newest first.
    func list() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == WorkflowFormat.fileExtension }.sorted { modified($0) > modified($1) }
    }

    func load(_ url: URL) throws -> WorkflowDocument {
        try WorkflowFormat.decode(Data(contentsOf: url))
    }

    /// Writes atomically, bumping the revision and modification date. With no `url`, the file is
    /// named after the workflow (made unique); returns where it was written.
    @discardableResult
    func save(_ document: inout WorkflowDocument, to url: URL? = nil, appVersion: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = url ?? uniqueURL(for: document.name)
        document.metadata.revision += 1
        document.metadata.modifiedAt = Date()
        if let appVersion { document.metadata.appVersion = appVersion }
        try WorkflowFormat.encode(document).write(to: destination, options: .atomic)
        discardAutosave(document.id)
        return destination
    }

    /// A copy with a new identity and name, saved next to the original.
    @discardableResult
    func duplicate(_ document: WorkflowDocument) throws -> (WorkflowDocument, URL) {
        var copy = document
        copy.id = UUID()
        copy.name = "\(document.name) copy"
        copy.metadata = WorkflowMetadata()
        let url = try save(&copy)
        return (copy, url)
    }

    // MARK: Autosave and recovery

    func autosave(_ document: WorkflowDocument) throws {
        try FileManager.default.createDirectory(at: autosaveFolder, withIntermediateDirectories: true)
        try WorkflowFormat.encode(document).write(to: autosaveURL(document.id), options: .atomic)
    }

    func discardAutosave(_ id: UUID) {
        try? FileManager.default.removeItem(at: autosaveURL(id))
    }

    /// Autosaved workflows left behind by a crash or forced quit, for "Recover unsaved changes?".
    func recoverable() -> [WorkflowDocument] {
        let files = (try? FileManager.default.contentsOfDirectory(at: autosaveFolder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == WorkflowFormat.fileExtension }.compactMap { try? load($0) }
    }

    // MARK: Helpers

    private func autosaveURL(_ id: UUID) -> URL {
        autosaveFolder.appendingPathComponent("\(id.uuidString).\(WorkflowFormat.fileExtension)")
    }

    /// "Portrait pipeline.mfworkflow", or "Portrait pipeline 2.mfworkflow" if that exists.
    func uniqueURL(for name: String) -> URL {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "Untitled Workflow" : cleaned
        var candidate = folder.appendingPathComponent("\(base).\(WorkflowFormat.fileExtension)")
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(index).\(WorkflowFormat.fileExtension)")
            index += 1
        }
        return candidate
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}
