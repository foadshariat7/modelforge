import Foundation
import Observation

/// User preferences persisted in `UserDefaults`.
///
/// An `@Observable` class (rather than scattered `@AppStorage`) so that
/// non-view code such as `AppState.memoryBudget` and later the download and
/// inference services read the same values views do and update together.
/// Secrets (HF token, API keys) never go here; they go to the Keychain
/// (Milestone 2+).
@Observable
final class AppSettings {
    enum Key {
        static let workflowsPath = "workflows.directory"
        static let trainingEnabled = "modules.training.enabled"
        static let cloudEnabled = "modules.cloud.enabled"
        static let linkedModelFolders = "storage.linkedModelFolders"
        static let memorySafetyMarginPercent = "memory.safetyMarginPercent"
        static let storagePath = "storage.modelsPath"
        static let reuseHuggingFaceCache = "storage.reuseHuggingFaceCache"
        static let autoUnloadMinutes = "generation.autoUnloadMinutes"
        static let recordMemoryCalibration = "generation.recordMemoryCalibration"
        static let hasCompletedOnboarding = "onboarding.completed"
        static let crashReportsEnabled = "privacy.crashReports.enabled"
        static let crashReportsAsked = "privacy.crashReports.asked"
        static let lastCrashScan = "privacy.crashReports.lastScan"
        static let cloudJobLimit = "cloud.limit.perJobUSD"
        static let cloudMonthlyLimit = "cloud.limit.monthlyUSD"
        static let cloudIdleMinutes = "cloud.instances.idleMinutes"
        static let cloudSecure = "cloud.instances.secure"
        static let cloudSendHFToken = "cloud.instances.sendHuggingFaceToken"
        static let cloudWorkerImage = "cloud.instances.workerImage"
    }

    static let defaultSafetyMarginPercent: Double = 0

    @ObservationIgnored private let defaults: UserDefaults

    /// Optional Module A. Off by default; shows the Train tab when on.
    var trainingEnabled: Bool {
        didSet { defaults.set(trainingEnabled, forKey: Key.trainingEnabled) }
    }

    /// Optional Module B. Off by default; shows the Cloud Jobs tab when on.
    var cloudEnabled: Bool {
        didSet { defaults.set(cloudEnabled, forKey: Key.cloudEnabled) }
    }

    /// Share of the GPU working set held back for other apps, in percent.
    var memorySafetyMarginPercent: Double {
        didSet {
            let clamped = min(max(memorySafetyMarginPercent, MemoryBudget.safetyMarginRange.lowerBound),
                              MemoryBudget.safetyMarginRange.upperBound)
            // Assigning inside didSet doesn't re-trigger it, so persist explicitly.
            if clamped != memorySafetyMarginPercent { memorySafetyMarginPercent = clamped }
            defaults.set(clamped, forKey: Key.memorySafetyMarginPercent)
        }
    }

    /// Model folders linked in place (Settings → Models & Storage), e.g. a ComfyUI `models` folder.
    var linkedModelFolders: [URL] {
        didSet { defaults.set(linkedModelFolders.map(\.path), forKey: Key.linkedModelFolders) }
    }

    /// Where downloaded models live. Can be an external drive.
    var storageDirectory: URL {
        didSet { defaults.set(storageDirectory.path, forKey: Key.storagePath) }
    }

    /// Where workflow files (`.mfworkflow`) are saved. Created on first save, not at launch.
    var workflowsDirectory: URL {
        didSet { defaults.set(workflowsDirectory.path, forKey: Key.workflowsPath) }
    }

    /// Link files already in `~/.cache/huggingface` instead of downloading them again.
    var reuseHuggingFaceCache: Bool {
        didSet { defaults.set(reuseHuggingFaceCache, forKey: Key.reuseHuggingFaceCache) }
    }

    /// Free the loaded model's memory after this many idle minutes (0 = never).
    var autoUnloadMinutes: Int {
        didSet { defaults.set(autoUnloadMinutes, forKey: Key.autoUnloadMinutes) }
    }

    /// Keep a local log of estimated vs. measured memory to improve estimates.
    var recordMemoryCalibration: Bool {
        didSet { defaults.set(recordMemoryCalibration, forKey: Key.recordMemoryCalibration) }
    }

    /// Set when the welcome guide is finished or skipped.
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }

    /// Opt-in anonymous crash reports (off by default).
    var crashReportsEnabled: Bool {
        didSet { defaults.set(crashReportsEnabled, forKey: Key.crashReportsEnabled) }
    }

    /// The one-time "send a report?" question after a crash was shown.
    var crashReportsAsked: Bool {
        didSet { defaults.set(crashReportsAsked, forKey: Key.crashReportsAsked) }
    }

    /// Crash logs older than this were already handled.
    var lastCrashScan: Date? {
        didSet { defaults.set(lastCrashScan, forKey: Key.lastCrashScan) }
    }

    // MARK: Cloud (Optional Module B)

    /// No single cloud job may be estimated above this (USD); rented GPUs are stopped when they reach it.
    var cloudJobLimitUSD: Double {
        didSet { defaults.set(cloudJobLimitUSD, forKey: Key.cloudJobLimit) }
    }

    /// Total cloud spending this calendar month (USD) before jobs are refused.
    var cloudMonthlyLimitUSD: Double {
        didSet { defaults.set(cloudMonthlyLimitUSD, forKey: Key.cloudMonthlyLimit) }
    }

    /// A rented GPU with nothing to do is shut down after this many minutes.
    var cloudIdleMinutes: Int {
        didSet { defaults.set(cloudIdleMinutes, forKey: Key.cloudIdleMinutes) }
    }

    /// RunPod Secure Cloud (vetted data centers) rather than Community Cloud (cheaper, individual hosts).
    var cloudSecure: Bool {
        didSet { defaults.set(cloudSecure, forKey: Key.cloudSecure) }
    }

    /// Give rented instances the Hugging Face token so they can download gated models. Off by default.
    var cloudSendHuggingFaceToken: Bool {
        didSet { defaults.set(cloudSendHuggingFaceToken, forKey: Key.cloudSendHFToken) }
    }

    /// Overrides the remote worker image (`MFWorkerImage` in Info.plist).
    var cloudWorkerImage: String {
        didSet { defaults.set(cloudWorkerImage, forKey: Key.cloudWorkerImage) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        trainingEnabled = defaults.bool(forKey: Key.trainingEnabled)
        cloudEnabled = defaults.bool(forKey: Key.cloudEnabled)
        reuseHuggingFaceCache = defaults.object(forKey: Key.reuseHuggingFaceCache) as? Bool ?? true
        autoUnloadMinutes = defaults.object(forKey: Key.autoUnloadMinutes) as? Int ?? 15
        recordMemoryCalibration = defaults.object(forKey: Key.recordMemoryCalibration) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        crashReportsEnabled = defaults.bool(forKey: Key.crashReportsEnabled)
        crashReportsAsked = defaults.bool(forKey: Key.crashReportsAsked)
        lastCrashScan = defaults.object(forKey: Key.lastCrashScan) as? Date
        cloudJobLimitUSD = defaults.object(forKey: Key.cloudJobLimit) as? Double ?? 2
        cloudMonthlyLimitUSD = defaults.object(forKey: Key.cloudMonthlyLimit) as? Double ?? 20
        cloudIdleMinutes = defaults.object(forKey: Key.cloudIdleMinutes) as? Int ?? 10
        cloudSecure = defaults.object(forKey: Key.cloudSecure) as? Bool ?? true
        cloudSendHuggingFaceToken = defaults.bool(forKey: Key.cloudSendHFToken)
        cloudWorkerImage = defaults.string(forKey: Key.cloudWorkerImage) ?? ""
        memorySafetyMarginPercent = defaults.object(forKey: Key.memorySafetyMarginPercent) as? Double
            ?? Self.defaultSafetyMarginPercent
        if let path = defaults.string(forKey: Key.workflowsPath), !path.isEmpty {
            workflowsDirectory = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            workflowsDirectory = Self.defaultWorkflowsDirectory
        }
        linkedModelFolders = (defaults.stringArray(forKey: Key.linkedModelFolders) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let path = defaults.string(forKey: Key.storagePath), !path.isEmpty {
            storageDirectory = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            storageDirectory = Self.defaultStorageDirectory
        }
    }

    /// `~/Documents/ModelForge Workflows`: visible in Finder, easy to back up and share.
    static var defaultWorkflowsDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        return documents.appendingPathComponent("ModelForge Workflows", isDirectory: true)
    }

    /// `~/Library/Application Support/ModelForge/Models`
    static var defaultStorageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ModelForge", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }
}
