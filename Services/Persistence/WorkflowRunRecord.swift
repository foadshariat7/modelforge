import Foundation
import SwiftData

/// One run of a workflow (schema V2): what ran, how it went and what it saved, with a snapshot
/// of the workflow so that exact version can be reopened even after the file changes.
@Model
final class WorkflowRunRecord {
    enum Outcome: String, Codable { case running, succeeded, failed, cancelled }

    @Attribute(.unique) var id: UUID
    var workflowID: UUID
    var workflowName: String
    var workflowRevision: Int
    var startedAt: Date
    var finishedAt: Date?
    var outcomeRaw: String
    /// The failure or cancellation message.
    var message: String?
    /// The `.mfworkflow` JSON that ran.
    var snapshotData: Data
    /// Per-node results (`[WorkflowRunNodeSummary]`, JSON).
    var nodesData: Data
    /// The run's event log (`[WorkflowRunLogEntry]`, JSON).
    var logData: Data
    /// Gallery records saved by the run.
    var savedRecordIDs: [UUID]

    init(id: UUID, workflowID: UUID, workflowName: String, workflowRevision: Int, startedAt: Date, snapshotData: Data) {
        self.id = id
        self.workflowID = workflowID
        self.workflowName = workflowName
        self.workflowRevision = workflowRevision
        self.startedAt = startedAt
        self.outcomeRaw = Outcome.running.rawValue
        self.snapshotData = snapshotData
        self.nodesData = Data()
        self.logData = Data()
        self.savedRecordIDs = []
    }

    var outcome: Outcome {
        get { Outcome(rawValue: outcomeRaw) ?? .failed }
        set { outcomeRaw = newValue.rawValue }
    }

    var snapshot: WorkflowDocument? { try? WorkflowFormat.decode(snapshotData) }
    var nodes: [WorkflowRunNodeSummary] { (try? JSONDecoder().decode([WorkflowRunNodeSummary].self, from: nodesData)) ?? [] }
    var log: [WorkflowRunLogEntry] { (try? JSONDecoder().decode([WorkflowRunLogEntry].self, from: logData)) ?? [] }
}

/// How one node did in a run.
nonisolated struct WorkflowRunNodeSummary: Codable, Equatable, Sendable {
    var node: UUID
    var title: String
    /// "succeeded", "failed", "cancelled", "skipped" or "pending".
    var status: String
    var backend: String?
    var seconds: Double?
    var seed: UInt32?
    var message: String?
}

/// One line of a run's log.
nonisolated struct WorkflowRunLogEntry: Codable, Equatable, Sendable {
    var date: Date
    var node: UUID?
    var text: String

    /// "12:04:31  Text to Image: finished in 14.2 s"
    func formatted(titles: [UUID: String]) -> String {
        let time = date.formatted(date: .omitted, time: .standard)
        if let node, let title = titles[node] { return "\(time)  \(title): \(text)" }
        return "\(time)  \(text)"
    }
}
