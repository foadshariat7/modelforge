import Foundation
import SwiftData

// MARK: - Providers

/// Cloud services ModelForge can use with the user's own account and key.
nonisolated enum CloudProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Hosted inference APIs: pay per generation, nothing to start or stop.
    case fal, replicate
    /// Rented GPU instances running ModelForge's own worker: pay per minute while running.
    case runpod

    var id: String { rawValue }

    enum Style: Sendable { case hosted, rentedGPU }

    var style: Style { self == .runpod ? .rentedGPU : .hosted }

    var title: String {
        switch self {
        case .fal: return "fal.ai"
        case .replicate: return "Replicate"
        case .runpod: return "RunPod"
        }
    }

    var summary: String {
        switch self {
        case .fal: return "Hosted models (FLUX, SDXL, SD 3.5, LTX-Video, Wan, HunyuanVideo, CogVideoX, Stable Audio). Pay per picture, video or clip."
        case .replicate: return "Hosted FLUX models. Pay per picture."
        case .runpod: return "Rents a GPU and runs ModelForge\u{2019}s own engine on it, so any Hugging Face model in your Library can run, and LoRAs can be trained. Pay per minute while it runs."
        }
    }

    var credential: CredentialStore.Account {
        switch self {
        case .fal: return .fal
        case .replicate: return .replicate
        case .runpod: return .runpod
        }
    }

    var keyPageURL: URL {
        switch self {
        case .fal: return URL(string: "https://fal.ai/dashboard/keys")!
        case .replicate: return URL(string: "https://replicate.com/account/api-tokens")!
        case .runpod: return URL(string: "https://console.runpod.io/user/settings")!
        }
    }

    var privacyURL: URL {
        switch self {
        case .fal: return URL(string: "https://fal.ai/privacy")!
        case .replicate: return URL(string: "https://replicate.com/privacy")!
        case .runpod: return URL(string: "https://www.runpod.io/legal/privacy-policy")!
        }
    }

    /// Where the user can see what they've been billed.
    var billingURL: URL {
        switch self {
        case .fal: return URL(string: "https://fal.ai/dashboard/billing")!
        case .replicate: return URL(string: "https://replicate.com/account/billing")!
        case .runpod: return URL(string: "https://console.runpod.io/user/billing")!
        }
    }
}

nonisolated enum CloudJobKind: String, Codable, Sendable {
    case image, video, audio, training

    var title: String {
        switch self {
        case .image: return "Image"
        case .video: return "Video"
        case .audio: return "Music"
        case .training: return "Training"
        }
    }
}

// MARK: - Estimates

/// What a cloud job will probably cost and take, shown (and confirmed) before it starts.
nonisolated struct CloudCostEstimate: Equatable, Sendable {
    var provider: CloudProviderKind
    /// Hosted model id ("fal-ai/flux/schnell") or the local model's name on a rented GPU.
    var model: String
    /// Rented GPUs only.
    var gpu: CloudGPU?
    var seconds: Double
    var usd: Double
    /// One line per cost item ("1 image × $0.003", "~6 min × $0.44/h").
    var breakdown: [String]
    /// Prices fetched from the provider just now (otherwise ModelForge's bundled table).
    var livePrice: Bool
    /// Extra the job may add if nothing else runs before the idle shutdown (rented GPUs).
    var idleUSD: Double = 0
}

/// A GPU type a rented provider offers.
nonisolated struct CloudGPU: Codable, Hashable, Identifiable, Sendable {
    /// Provider id, e.g. "NVIDIA GeForce RTX 4090".
    var id: String
    var name: String
    var memoryGB: Int
    var securePerHour: Double?
    var communityPerHour: Double?
    /// Throughput relative to an RTX 4090 (rough, for time estimates).
    var speed: Double

    func pricePerHour(secure: Bool) -> Double? {
        secure ? securePerHour : (communityPerHour ?? securePerHour)
    }
}

// MARK: - Spending limits

nonisolated enum SpendLimits {
    enum Decision: Equatable {
        case ok
        case overJobLimit(limit: Double)
        case overMonthlyLimit(remaining: Double)
    }

    /// Checked before every job, with the cost the user is about to confirm.
    static func check(estimate: Double, jobLimit: Double, monthlyLimit: Double, spentThisMonth: Double) -> Decision {
        if estimate > jobLimit { return .overJobLimit(limit: jobLimit) }
        let remaining = max(0, monthlyLimit - spentThisMonth)
        if estimate > remaining { return .overMonthlyLimit(remaining: remaining) }
        return .ok
    }

    static func message(_ decision: Decision, estimate: Double) -> String? {
        switch decision {
        case .ok: return nil
        case .overJobLimit(let limit):
            return "This job is estimated at \(usd(estimate)), above your \(usd(limit)) per-job limit. Raise the limit in Settings \u{2192} Cloud, or choose a cheaper option."
        case .overMonthlyLimit(let remaining):
            return "This job is estimated at \(usd(estimate)), but only \(usd(remaining)) is left of this month\u{2019}s cloud limit. Raise the limit in Settings \u{2192} Cloud to continue."
        }
    }

    /// "$0.003", "$0.42", "$12.50".
    static func usd(_ value: Double) -> String {
        if value > 0, value < 0.01 { return String(format: "$%.3f", value) }
        return String(format: "$%.2f", value)
    }

    static func monthStart(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.dateInterval(of: .month, for: date)?.start ?? date
    }
}

// MARK: - Persistence

/// One cloud generation or training job: what ran where, what it was estimated to cost and cost.
@Model
final class CloudJob {
    enum Status: String, Codable {
        case waiting, startingInstance, uploading, running, downloading, completed, failed, cancelled

        var title: String {
            switch self {
            case .waiting: return "Waiting"
            case .startingInstance: return "Starting GPU"
            case .uploading: return "Uploading"
            case .running: return "Running"
            case .downloading: return "Downloading results"
            case .completed: return "Done"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            }
        }

        var isActive: Bool { ![.completed, .failed, .cancelled].contains(self) }
    }

    @Attribute(.unique) var id: UUID
    var providerRaw: String
    var kindRaw: String
    var modelName: String
    /// Hosted model id, or "<repo> on <GPU>" for rented GPUs.
    var remoteModel: String
    var statusRaw: String
    var createdAt: Date
    var finishedAt: Date?
    var estimatedUSD: Double
    /// Hosted: the price of what was produced. Rented GPUs: nil (billed as instance time).
    var costUSD: Double?
    /// Provider request/prediction id (for support and cancelling).
    var remoteID: String?
    var instanceID: String?
    /// What was sent to the provider, as shown in the confirmation.
    var uploadSummary: String
    var errorMessage: String?
    /// The Gallery record (generation) or training run it produced.
    var resultID: UUID?

    init(provider: CloudProviderKind, kind: CloudJobKind, modelName: String, remoteModel: String,
         estimatedUSD: Double, uploadSummary: String) {
        id = UUID()
        providerRaw = provider.rawValue
        kindRaw = kind.rawValue
        self.modelName = modelName
        self.remoteModel = remoteModel
        statusRaw = Status.waiting.rawValue
        createdAt = .now
        self.estimatedUSD = estimatedUSD
        self.uploadSummary = uploadSummary
    }

    var provider: CloudProviderKind { CloudProviderKind(rawValue: providerRaw) ?? .fal }
    var kind: CloudJobKind { CloudJobKind(rawValue: kindRaw) ?? .image }
    var status: Status {
        get { Status(rawValue: statusRaw) ?? .failed }
        set { statusRaw = newValue.rawValue; if !newValue.isActive { finishedAt = .now } }
    }
}

/// A rented GPU instance ModelForge started. Its cost is time × hourly rate.
@Model
final class CloudInstance {
    @Attribute(.unique) var id: String
    var providerRaw: String
    var gpuName: String
    var costPerHour: Double
    var startedAt: Date
    var stoppedAt: Date?
    var lastError: String?

    init(id: String, provider: CloudProviderKind, gpuName: String, costPerHour: Double, startedAt: Date = .now) {
        self.id = id
        providerRaw = provider.rawValue
        self.gpuName = gpuName
        self.costPerHour = costPerHour
        self.startedAt = startedAt
    }

    var provider: CloudProviderKind { CloudProviderKind(rawValue: providerRaw) ?? .runpod }
    var isRunning: Bool { stoppedAt == nil }

    func cost(at date: Date = .now) -> Double {
        max(0, (stoppedAt ?? date).timeIntervalSince(startedAt)) / 3600 * costPerHour
    }
}

nonisolated enum CloudSpend {
    /// Spent (or committed) this month: hosted job costs (estimates for running ones) plus instance time.
    static func thisMonth(jobs: [CloudJob], instances: [CloudInstance], now: Date = .now, calendar: Calendar = .current) -> Double {
        let start = SpendLimits.monthStart(now, calendar: calendar)
        let hosted = jobs.filter { $0.createdAt >= start && $0.provider.style == .hosted && $0.status != .cancelled }
            .reduce(0) { $0 + ($1.costUSD ?? ($1.status.isActive ? $1.estimatedUSD : 0)) }
        let rented = instances.reduce(0.0) { total, instance in
            let from = max(instance.startedAt, start)
            let to = instance.stoppedAt ?? now
            return total + max(0, to.timeIntervalSince(from)) / 3600 * instance.costPerHour
        }
        return hosted + rented
    }
}
