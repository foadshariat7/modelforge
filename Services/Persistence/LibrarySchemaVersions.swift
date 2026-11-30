import Foundation
import SwiftData

// Versioned schema for the library store (spec §2.3: no breaking migrations without a strategy).
//
// Version 1 is the schema libraries had before Phase 3: six model types. Its classes below are
// frozen copies of those types (stored fields only), so V1 keeps describing what is on disk even
// as the live classes change. Never edit them.
//
// Version 2 (Phase 3) adds workflow run history (`WorkflowRunRecord`) and four optional fields on
// `GenerationRecord` that link a result to the workflow run that made it. Nothing is removed or
// renamed, so the migration is lightweight.
//
// How to change a stored model later:
//  1. Copy the current live `@Model` classes into the newest `LibrarySchemaVN` as nested types
//     (frozen snapshots, stored fields only), replacing its references to the live classes.
//  2. Add `LibrarySchemaVN+1` listing the live types and point `LibraryStore.schema` at it.
//  3. Append a `MigrationStage` (`.lightweight` for added optional fields or new types,
//     `.custom` otherwise) and a test that opens a VN store fixture and finds its records.

nonisolated enum LibrarySchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [InstalledModel.self, DownloadRecord.self, GenerationRecord.self, TrainingRun.self, CloudJob.self, CloudInstance.self]
    }

    @Model
    final class InstalledModel {
        @Attribute(.unique) var id: String
        var kindRaw: String
        var descriptorData: Data
        var variantData: Data
        var architectureRaw: String
        var localPath: String
        var diskBytes: Int64
        var installedAt: Date
        var lastUsedAt: Date?
        var availableRevision: String?

        init(id: String) {
            self.id = id
            kindRaw = ""; descriptorData = Data(); variantData = Data(); architectureRaw = ""
            localPath = ""; diskBytes = 0; installedAt = .now
        }
    }

    @Model
    final class DownloadRecord {
        @Attribute(.unique) var id: UUID
        var requestData: Data
        var createdAt: Date
        var isPaused: Bool
        var errorMessage: String?

        init(id: UUID) {
            self.id = id
            requestData = Data(); createdAt = .now; isPaused = false
        }
    }

    @Model
    final class GenerationRecord {
        @Attribute(.unique) var id: UUID
        var createdAt: Date
        var kindRaw: String
        var modelID: String
        var modelName: String
        var architectureRaw: String
        var prompt: String
        var requestData: Data
        var filePaths: [String]
        var seed: Int64
        var seconds: Double
        var peakMemoryBytes: Int64
        var estimatedMemoryBytes: Int64
        var targetRaw: String
        var cloudCostCents: Int?

        init(id: UUID) {
            self.id = id
            createdAt = .now; kindRaw = ""; modelID = ""; modelName = ""; architectureRaw = ""; prompt = ""
            requestData = Data(); filePaths = []; seed = 0; seconds = 0; peakMemoryBytes = 0; estimatedMemoryBytes = 0; targetRaw = ""
        }
    }

    @Model
    final class TrainingRun {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var updatedAt: Date
        var baseModelID: String
        var baseModelName: String
        var architectureRaw: String
        var configData: Data
        var itemsData: Data
        var statusRaw: String
        var step: Int
        var totalSteps: Int
        var lossesData: Data
        var samplesData: Data
        var estimatedBytes: Int64
        var peakMemoryBytes: Int64
        var trainingSeconds: Double
        var errorMessage: String?
        var loraModelID: String?
        var folderPath: String

        init(id: UUID) {
            self.id = id
            name = ""; createdAt = .now; updatedAt = .now; baseModelID = ""; baseModelName = ""; architectureRaw = ""
            configData = Data(); itemsData = Data(); statusRaw = ""; step = 0; totalSteps = 0; lossesData = Data(); samplesData = Data()
            estimatedBytes = 0; peakMemoryBytes = 0; trainingSeconds = 0; folderPath = ""
        }
    }

    @Model
    final class CloudJob {
        @Attribute(.unique) var id: UUID
        var providerRaw: String
        var kindRaw: String
        var modelName: String
        var remoteModel: String
        var statusRaw: String
        var createdAt: Date
        var finishedAt: Date?
        var estimatedUSD: Double
        var costUSD: Double?
        var remoteID: String?
        var instanceID: String?
        var uploadSummary: String
        var errorMessage: String?
        var resultID: UUID?

        init(id: UUID) {
            self.id = id
            providerRaw = ""; kindRaw = ""; modelName = ""; remoteModel = ""; statusRaw = ""; createdAt = .now
            estimatedUSD = 0; uploadSummary = ""
        }
    }

    @Model
    final class CloudInstance {
        @Attribute(.unique) var id: String
        var providerRaw: String
        var gpuName: String
        var costPerHour: Double
        var startedAt: Date
        var stoppedAt: Date?
        var lastError: String?

        init(id: String) {
            self.id = id
            providerRaw = ""; gpuName = ""; costPerHour = 0; startedAt = .now
        }
    }
}

nonisolated enum LibrarySchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [InstalledModel.self, DownloadRecord.self, GenerationRecord.self, TrainingRun.self, CloudJob.self, CloudInstance.self,
         WorkflowRunRecord.self]
    }
}

nonisolated enum LibraryMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [LibrarySchemaV1.self, LibrarySchemaV2.self] }
    static var stages: [MigrationStage] { [v1ToV2] }

    /// Adds `WorkflowRunRecord` and the optional workflow fields on `GenerationRecord`.
    static let v1ToV2 = MigrationStage.lightweight(fromVersion: LibrarySchemaV1.self, toVersion: LibrarySchemaV2.self)
}
