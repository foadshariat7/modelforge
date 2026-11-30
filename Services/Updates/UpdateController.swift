import Foundation
import Observation
import Sparkle

/// Automatic updates with Sparkle (spec §14): a signed appcast, EdDSA-signed
/// archives, checks once a day.
///
/// Release builds get the feed URL and public key from build settings
/// (Scripts/build_release.sh). Development builds have neither, so updates
/// are switched off and Settings says why, instead of failing at runtime.
@Observable
final class UpdateController {
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init(bundle: Bundle = .main) {
        guard Self.isConfigured(bundle: bundle) else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        observeAvailability(of: controller.updater)
    }

    /// Sparkle changes `canCheckForUpdates` on the main thread (while a check runs, it's false).
    private func observeAvailability(of updater: SPUUpdater) {
        canCheckForUpdates = updater.canCheckForUpdates
        observation = updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
    }

    /// Whether this build has an appcast URL and a public EdDSA key.
    nonisolated static func isConfigured(bundle: Bundle) -> Bool {
        let feed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String) ?? ""
        let key = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? ""
        return URL(string: feed)?.scheme == "https" && key.count >= 40
    }

    var isEnabled: Bool { controller != nil }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    var lastCheck: Date? { controller?.updater.lastUpdateCheckDate }

    static var currentVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
