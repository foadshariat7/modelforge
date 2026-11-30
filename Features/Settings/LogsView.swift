import AppKit
import SwiftUI

/// In-app log viewer (spec §13): engine logs, the setup log and the memory
/// calibration log, with search, copy and Reveal in Finder. Anything that looks
/// like a credential is masked before it's shown or copied.
struct LogsView: View {
    static let windowID = "logs"

    @Environment(AppState.self) private var appState
    @State private var selection: String = LogsView.setupLogName
    @State private var files: [URL] = []
    @State private var text = ""
    @State private var filter = ""

    static let setupLogName = "Engine setup (this session)"
    /// Show at most this much of a file (the end, where the latest entries are).
    static let maxBytes = 512 * 1024

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Log", selection: $selection) {
                    Text(Self.setupLogName).tag(Self.setupLogName)
                    ForEach(files, id: \.lastPathComponent) { Text($0.lastPathComponent).tag($0.lastPathComponent) }
                }
                .frame(maxWidth: 320)
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                Button { reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
                Button { copy() } label: { Label("Copy", systemImage: "doc.on.doc") }
                Button { reveal() } label: { Label("Show in Finder", systemImage: "folder") }
            }
            .labelStyle(.titleAndIcon)
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    Text(visibleText.isEmpty ? "Nothing logged yet." : visibleText)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .id("end")
                }
                .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            .accessibilityLabel("Log contents")
        }
        .frame(minWidth: 640, minHeight: 420)
        .navigationTitle("Logs")
        .onAppear {
            // Most useful first: the engine log, unless an engine install ran this session.
            if appState.runtime.log.isEmpty { selection = "engine.log" }
            reload()
        }
        .onChange(of: selection) { _, _ in reload() }
    }

    private var visibleText: String {
        guard !filter.isEmpty else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(filter) }
            .joined(separator: "\n")
    }

    private func reload() {
        let folder = appState.runtime.layout.logs
        files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["log", "jsonl", "txt"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if selection == Self.setupLogName {
            text = Self.redact(appState.runtime.log.joined(separator: "\n"))
        } else if let file = files.first(where: { $0.lastPathComponent == selection }) {
            text = Self.redact(Self.tail(of: file, maxBytes: Self.maxBytes))
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(visibleText, forType: .string)
    }

    private func reveal() {
        let folder = appState.runtime.layout.logs
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let file = files.first(where: { $0.lastPathComponent == selection }) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    /// The last `maxBytes` of a file, starting at a line boundary.
    nonisolated static func tail(of url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let newline = text.firstIndex(of: "\n") { text = "\u{2026}" + text[newline...] }
        return text
    }

    /// Masks Hugging Face tokens, bearer tokens and API-key-looking query parameters.
    nonisolated static func redact(_ text: String) -> String {
        let patterns = [
            #"(?i)(authorization:\s*key\s+)[^\s\"]+"#,
            #"(?i)(\"(?:api_?key|token|secret|authorization)\"\s*:\s*\")[^\"]+"#,
            #"(?i)((?:x-amz-signature|signature|x-goog-signature)=)[^&\s]+"#,
            #"hf_[A-Za-z0-9]{16,}"#,
            #"(?i)(bearer\s+)[A-Za-z0-9._\-]{8,}"#,
            #"(?i)((?:token|api_?key|key)=)[A-Za-z0-9._\-]{8,}"#,
        ]
        var result = text
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            let template = regex.numberOfCaptureGroups > 0 ? "$1\u{2022}\u{2022}\u{2022}\u{2022}" : "\u{2022}\u{2022}\u{2022}\u{2022}"
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }
}

/// Help → Logs (needs `openWindow`, so it's a view).
struct OpenLogsButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Logs") { openWindow(id: LogsView.windowID) }
            .keyboardShortcut("l", modifiers: [.command, .option])
    }
}
