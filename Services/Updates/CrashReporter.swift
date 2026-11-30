import AppKit
import Foundation

/// Opt-in, anonymous crash reports (spec §14).
///
/// - Off unless the user turns it on (Settings, or the one-time question after a crash).
/// - Only in builds configured with a report URL (`MFCrashReportURL`); development builds never send.
/// - Reports are macOS's own crash logs for ModelForge, with every identifier and
///   user-name path removed before upload.
nonisolated enum CrashReports {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    }

    /// ModelForge crash logs newer than `since`.
    static func pending(since: Date, in directory: URL = directory) -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return files.filter {
            $0.lastPathComponent.hasPrefix("ModelForge") && $0.pathExtension == "ips"
                && ((try? $0.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast) > since
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Keys that identify a person, a Mac or a session.
    static let identifyingKeys: Set<String> = [
        "crashReporterKey", "deviceIdentifierForVendor", "userID", "bootSessionUUID", "sleepWakeUUID",
        "incident", "incident_id", "coalitionID", "pid", "parentPid", "beta_identifier", "sessionID",
    ]

    /// An .ips file is a JSON header line followed by a JSON body. Removes identifying keys at
    /// any depth and replaces user names in paths.
    static func sanitize(_ text: String) -> String {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let cleaned = parts.map { part -> String in
            guard let data = part.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
                  let out = try? JSONSerialization.data(withJSONObject: strip(object), options: [.sortedKeys]) else { return "[Unparseable crash data omitted]" }
            return String(decoding: out, as: UTF8.self)
        }
        return maskUserPaths(cleaned.joined(separator: "\n"))
    }

    private static func strip(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.filter { !identifyingKeys.contains($0.key) }.mapValues(strip)
        }
        if let array = value as? [Any] { return array.map(strip) }
        return value
    }

    /// "/Users/jane/…" → "/Users/USER/…", in plain and JSON-escaped ("\/Users\/jane") form.
    static func maskUserPaths(_ text: String) -> String {
        var result = text
        for pattern in [#"/Users/[^/"\\\s]+"#, #"\\/Users\\/[^\\"\s]+"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let template = pattern.hasPrefix("\\\\") ? #"\\/Users\\/USER"# : "/Users/USER"
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return result
    }
}

/// Finds new crash logs at launch and, with permission, sends them.
@MainActor
final class CrashReporter {
    private let settings: AppSettings
    private let endpoint: URL?
    private let session: URLSession

    init(settings: AppSettings, bundle: Bundle = .main, session: URLSession = .shared) {
        self.settings = settings
        let value = (bundle.object(forInfoDictionaryKey: "MFCrashReportURL") as? String) ?? ""
        endpoint = URL(string: value).flatMap { $0.scheme == "https" ? $0 : nil }
        self.session = session
    }

    /// Release builds with a report URL show the Settings toggle.
    var isAvailable: Bool { endpoint != nil }

    func checkAtLaunch() {
        guard let endpoint else { return }
        let since = settings.lastCrashScan ?? Date()
        settings.lastCrashScan = Date()
        let reports = CrashReports.pending(since: since)
        guard !reports.isEmpty else { return }
        if !settings.crashReportsEnabled {
            guard !settings.crashReportsAsked else { return }
            settings.crashReportsAsked = true
            let alert = NSAlert()
            alert.messageText = "ModelForge quit unexpectedly last time"
            alert.informativeText = "Send an anonymous crash report? It contains technical details about the crash only: no prompts, images, file names or identifiers. You can change this in Settings."
            alert.addButton(withTitle: "Send Reports")
            alert.addButton(withTitle: "Don\u{2019}t Send")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            settings.crashReportsEnabled = true
        }
        Task { await send(reports, to: endpoint) }
    }

    private func send(_ files: [URL], to endpoint: URL) async {
        let info = Bundle.main.infoDictionary
        for file in files.prefix(5) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let body: [String: String] = [
                "app_version": info?["CFBundleShortVersionString"] as? String ?? "",
                "build": info?["CFBundleVersion"] as? String ?? "",
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "report": CrashReports.sanitize(text),
            ]
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            _ = try? await session.data(for: request)
        }
    }
}
