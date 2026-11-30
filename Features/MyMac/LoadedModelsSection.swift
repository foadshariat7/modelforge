import SwiftUI

/// My Mac → "Loaded now" (Phase 5): each model the engine keeps in memory, its measured size,
/// whether a running workflow uses it, and Release for each or all.
struct LoadedModelsSection: View {
    let loaded: LoadedModels
    /// A generation is running: releasing would only slow it down.
    let busy: Bool
    let budget: UInt64

    var body: some View {
        Section {
            if loaded.rows.isEmpty {
                Text(loaded.lastUpdated == nil ? "Checking\u{2026}" : "No models are loaded. The next generation loads its model.")
                    .foregroundStyle(.secondary)
            }
            ForEach(loaded.rows) { row in
                LabeledContent {
                    HStack(spacing: StudioTokens.Space.s) {
                        Text(ByteFormatting.string(row.object.bytes)).monospacedDigit().foregroundStyle(.secondary)
                        Button("Release") { Task { await loaded.release(row) } }
                            .disabled(busy || row.object.inUse)
                            .help(row.object.inUse ? "A running workflow uses it." : "Free its memory. The next run that needs it loads it again.")
                    }
                } label: {
                    Text(row.name)
                    Text(row.object.inUse ? "\(row.kindTitle) \u{00B7} in use by a running workflow" : "\(row.kindTitle) \u{00B7} \(Self.idle(row.object.idleSeconds))")
                }
            }
            if loaded.runObjectBytes > 0 {
                LabeledContent("Workflow results in progress", value: ByteFormatting.string(loaded.runObjectBytes))
            }
        } header: {
            HStack {
                Text("Loaded now")
                Spacer()
                if loaded.rows.count > 1 || (loaded.rows.count == 1 && !busy) {
                    Button("Release All") { Task { await loaded.releaseAll() } }
                        .disabled(busy).controlSize(.small)
                }
            }
        } footer: {
            Text("The engine keeps models in memory so the next run starts quickly\(loaded.rows.count > 1 ? ", \(ByteFormatting.string(loaded.totalBytes)) in all" : ""). When a new model wouldn\u{2019}t fit in the \(ByteFormatting.string(budget)) budget, the one unused longest is released first. Everything is released after the idle time set in Settings.")
                .foregroundStyle(.secondary)
        }
        .task {
            // Answered at once by the engine; cheap enough to keep fresh while visible.
            while !Task.isCancelled {
                await loaded.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    static func idle(_ seconds: Double) -> String {
        seconds < 60 ? "used just now" : seconds < 3600 ? "used \(Int(seconds / 60)) min ago" : "used \(Int(seconds / 3600)) h ago"
    }
}
