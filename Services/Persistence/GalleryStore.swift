import Foundation
import Observation
import SwiftData

/// Past generations, newest first.
@Observable
final class GalleryStore {
    private(set) var records: [GenerationRecord] = []
    @ObservationIgnored let context: ModelContext
    /// Tests: runs before each save in `add`, to simulate a database that refuses to save.
    @ObservationIgnored var beforeSave: (() throws -> Void)?

    init(container: ModelContainer) {
        context = ModelContext(container)
        reload()
    }

    func reload() {
        let descriptor = FetchDescriptor<GenerationRecord>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        records = (try? context.fetch(descriptor)) ?? []
    }

    func record(id: UUID) -> GenerationRecord? { records.first { $0.id == id } }

    @discardableResult
    func add(_ record: GenerationRecord) throws -> GenerationRecord {
        context.insert(record)
        try beforeSave?()
        try context.save()
        reload()
        return record
    }

    /// Moves the files to the Trash and forgets the records.
    func delete(_ records: [GenerationRecord]) throws {
        for record in records {
            for file in record.files where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
            context.delete(record)
        }
        try context.save()
        reload()
    }
}

/// Filters for the Gallery grid. Pure, so it's easy to test.
nonisolated struct GalleryFilter: Equatable, Sendable {
    enum DateRange: String, CaseIterable, Identifiable, Sendable {
        case all, today, week, month
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "Any Time"
            case .today: return "Today"
            case .week: return "Past 7 Days"
            case .month: return "Past 30 Days"
            }
        }
        func includes(_ date: Date, now: Date, calendar: Calendar = .current) -> Bool {
            switch self {
            case .all: return true
            case .today: return calendar.isDate(date, inSameDayAs: now)
            case .week: return date >= now.addingTimeInterval(-7 * 86_400)
            case .month: return date >= now.addingTimeInterval(-30 * 86_400)
            }
        }
    }

    var text = ""
    var modelID: String?
    var kind: GenerationRecord.Kind?
    var dateRange: DateRange = .all

    struct Item: Sendable {
        var prompt: String
        var modelName: String
        var modelID: String
        var kind: GenerationRecord.Kind
        var createdAt: Date
    }

    func matches(_ item: Item, now: Date = .now) -> Bool {
        if let modelID, item.modelID != modelID { return false }
        if let kind, item.kind != kind { return false }
        if !dateRange.includes(item.createdAt, now: now) { return false }
        let query = text.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            let terms = query.lowercased().split(separator: " ")
            let haystack = (item.prompt + " " + item.modelName).lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
        return true
    }
}

extension GenerationRecord {
    var filterItem: GalleryFilter.Item {
        .init(prompt: prompt, modelName: modelName, modelID: modelID, kind: kind, createdAt: createdAt)
    }
}
