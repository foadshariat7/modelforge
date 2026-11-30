import Foundation
import SwiftData

/// A model version installed on disk.
///
/// Stores enough to estimate memory offline (components are kept), so Library
/// badges work without a network connection.
@Model
final class InstalledModel {
    enum Kind: String, Codable { case model, lora }

    /// "<descriptor id>#<variant id>".
    @Attribute(.unique) var id: String
    var kindRaw: String
    var descriptorData: Data
    var variantData: Data
    var architectureRaw: String
    var localPath: String
    var diskBytes: Int64
    var installedAt: Date
    var lastUsedAt: Date?
    /// Latest revision seen on the source, when newer than the installed one.
    var availableRevision: String?

    init(id: String, kind: Kind, descriptor: ModelDescriptor, variant: WeightsVariant,
         architecture: ModelArchitecture, localPath: String, diskBytes: Int64, installedAt: Date = .now) {
        self.id = id
        self.kindRaw = kind.rawValue
        self.descriptorData = (try? JSONEncoder().encode(descriptor)) ?? Data()
        self.variantData = (try? JSONEncoder().encode(variant)) ?? Data()
        self.architectureRaw = architecture.rawValue
        self.localPath = localPath
        self.diskBytes = diskBytes
        self.installedAt = installedAt
    }

    var kind: Kind { Kind(rawValue: kindRaw) ?? .model }
    var architecture: ModelArchitecture { ModelArchitecture(rawValue: architectureRaw) ?? .unknown }
    var descriptor: ModelDescriptor? { try? JSONDecoder().decode(ModelDescriptor.self, from: descriptorData) }
    var variant: WeightsVariant? { try? JSONDecoder().decode(WeightsVariant.self, from: variantData) }
    var folderURL: URL { URL(fileURLWithPath: localPath, isDirectory: true) }

    func update(descriptor: ModelDescriptor, variant: WeightsVariant) {
        descriptorData = (try? JSONEncoder().encode(descriptor)) ?? descriptorData
        variantData = (try? JSONEncoder().encode(variant)) ?? variantData
    }
}

/// A queued, running or paused download. Progress lives in the `.part` files
/// on disk, so only the request needs saving.
@Model
final class DownloadRecord {
    @Attribute(.unique) var id: UUID
    var requestData: Data
    var createdAt: Date
    var isPaused: Bool
    var errorMessage: String?

    init(request: DownloadRequest) {
        self.id = request.id
        self.requestData = (try? JSONEncoder().encode(request)) ?? Data()
        self.createdAt = request.createdAt
        self.isPaused = false
    }

    var request: DownloadRequest? { try? JSONDecoder().decode(DownloadRequest.self, from: requestData) }
}

nonisolated enum LibraryStore {
    /// The current schema, built from the newest version in `LibraryMigrationPlan`.
    static var schema: Schema { Schema(versionedSchema: LibrarySchemaV2.self) }

    /// `~/Library/Application Support/ModelForge/Library.store`
    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("Library.store")
    }

    static func makeContainer(inMemory: Bool = false, url: URL? = nil) throws -> ModelContainer {
        let configuration = inMemory
            ? ModelConfiguration("ModelForgeLibrary", schema: schema, isStoredInMemoryOnly: true)
            : ModelConfiguration("ModelForgeLibrary", schema: schema, url: url ?? defaultURL)
        return try ModelContainer(for: schema, migrationPlan: LibraryMigrationPlan.self, configurations: configuration)
    }
}
