import AppKit
import SwiftUI

// MARK: - Tokens

/// The few spacing, type and size decisions every screen shares. Feature views use these
/// instead of their own padding values, so the app keeps one rhythm.
enum StudioTokens {
    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let s: CGFloat = 12
        static let m: CGFloat = 16
        static let l: CGFloat = 24
        static let xl: CGFloat = 32
    }

    enum Typography {
        /// Empty states and first-run pages only; working screens rely on the toolbar title.
        static let introduction = Font.system(size: 23, weight: .semibold)
        static let sectionHeading = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 13)
        static let metadata = Font.system(size: 11)
    }

    /// The generation inspector on the right of each creation workspace.
    static let inspectorMinWidth: CGFloat = 300
    static let inspectorIdealWidth: CGFloat = 336
    static let inspectorMaxWidth: CGFloat = 400
    /// Below this detail width a workspace switches to separate Canvas and Controls modes.
    static let compactWorkspaceWidth: CGFloat = 720
    /// About 68 characters of 13 pt text.
    static let readableWidth: CGFloat = 560
    static let controlRadius: CGFloat = 7
    static let tileRadius: CGFloat = 11
}

/// Semantic surfaces. Text and controls use the system's own colors; only the two large
/// surfaces are tuned, and both fall back to system colors when contrast is increased.
enum StudioTheme {
    static let canvas = Color(nsColor: dynamic(light: 0xF5F5F7, dark: 0x17181B, fallback: .underPageBackgroundColor))
    static let panel = Color(nsColor: dynamic(light: 0xFFFFFF, dark: 0x222328, fallback: .controlBackgroundColor))
    static let surface = panel

    private static func dynamic(light: Int, dark: Int, fallback: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { return fallback }
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

// MARK: - Workspace shell

/// Canvas in the center, a resizable inspector on the right with its action bar pinned below
/// the scrolling controls. In a narrow window it becomes two explicit modes (Canvas, Controls)
/// instead of squeezing both; switching keeps all state because both views stay alive.
struct WorkspaceShell<Canvas: View, Inspector: View, Footer: View>: View {
    @ViewBuilder var canvas: Canvas
    @ViewBuilder var inspector: Inspector
    @ViewBuilder var footer: Footer
    @State private var compactMode: CompactMode = .controls

    enum CompactMode: String, CaseIterable, Identifiable {
        case canvas = "Canvas", controls = "Controls"
        var id: String { rawValue }
    }

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width < StudioTokens.compactWorkspaceWidth {
                VStack(spacing: 0) {
                    Picker("Show", selection: $compactMode) {
                        ForEach(CompactMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .padding(StudioTokens.Space.xs)
                    Divider()
                    ZStack {
                        canvasColumn.opacity(compactMode == .canvas ? 1 : 0)
                            .allowsHitTesting(compactMode == .canvas)
                            .accessibilityHidden(compactMode != .canvas)
                        inspectorColumn.opacity(compactMode == .controls ? 1 : 0)
                            .allowsHitTesting(compactMode == .controls)
                            .accessibilityHidden(compactMode != .controls)
                    }
                }
            } else {
                HSplitView {
                    canvasColumn.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                    inspectorColumn
                        .frame(minWidth: StudioTokens.inspectorMinWidth, idealWidth: StudioTokens.inspectorIdealWidth,
                               maxWidth: StudioTokens.inspectorMaxWidth, maxHeight: .infinity)
                }
            }
        }
    }

    private var canvasColumn: some View {
        canvas.frame(maxWidth: .infinity, maxHeight: .infinity).background(StudioTheme.canvas)
    }

    private var inspectorColumn: some View {
        VStack(spacing: 0) {
            inspector.frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .background(StudioTheme.panel)
    }
}

/// The primary action, always visible below the inspector's controls. When generation isn't
/// possible the button stays put and the reason is written next to it, not hidden in a tooltip.
struct GenerationActionBar: View {
    /// What will be queued, e.g. "1024 × 1024 · 1 image · This Mac".
    let summary: String
    /// Why Generate is unavailable, or nil when it's ready.
    let blocker: String?
    /// Another job is running, so this one joins the queue.
    let queueBusy: Bool
    /// A job of this workspace is running and can be cancelled.
    let canCancel: Bool
    let generate: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            if let blocker {
                Label(blocker, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(summary)
                    .font(StudioTokens.Typography.metadata)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(2)
            }
            HStack(spacing: StudioTokens.Space.xs) {
                Button(action: generate) {
                    Label(queueBusy ? "Add to Queue" : "Generate", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(blocker != nil)
                .help(queueBusy ? "Add to the queue (\u{2318}\u{21A9})" : "Generate (\u{2318}\u{21A9})")
                if canCancel {
                    Button(action: cancel) {
                        Label("Cancel", systemImage: "stop.fill")
                    }
                    .controlSize(.large)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Cancel the current generation (\u{2318}.)")
                }
            }
        }
        .padding(StudioTokens.Space.m)
    }
}

// MARK: - Notices and empty states

/// A one-line state message with a symbol, so meaning never depends on color alone.
struct StatusNotice: View {
    enum Tone { case info, success, caution, failure }
    let text: String
    var tone: Tone = .info

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.callout)
    }

    private var symbol: String {
        switch tone {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch tone {
        case .info: return .secondary
        case .success: return .green
        case .caution: return .orange
        case .failure: return .red
        }
    }
}

/// A concise empty state: what this place is for and the one useful next step.
struct StudioEmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: StudioTokens.Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: StudioTokens.Space.xs) {
                Text(title).font(StudioTokens.Typography.introduction)
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(StudioTokens.Space.xl)
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension StudioEmptyState where Actions == EmptyView {
    init(symbol: String, title: String, message: String) {
        self.init(symbol: symbol, title: title, message: message) { EmptyView() }
    }
}

/// A section heading for panels outside a Form.
struct StudioSectionHeading: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xxs) {
            Text(title).font(StudioTokens.Typography.sectionHeading)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
