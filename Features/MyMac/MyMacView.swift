import AppKit
import SwiftUI

/// "My Mac": the hardware every memory estimate is compared against.
struct MyMacView: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel = MyMacViewModel()

    var body: some View {
        let hardware = appState.hardware
        let budget = appState.memoryBudget

        Form {
            // Current state first: what macOS reports right now.
            Section {
                memoryInUseRow(total: hardware.totalMemoryBytes)
            } header: {
                HStack {
                    Text("Memory right now")
                    Spacer()
                    if let updated = viewModel.lastUpdated {
                        Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }

            Section {
                LabeledContent {
                    Text(ByteFormatting.string(budget.usableBytes)).fontWeight(.semibold).monospacedDigit()
                } label: {
                    Text("Model memory budget")
                    Text("What ModelForge plans models against: the GPU working set macOS recommends for one app\(appState.settings.memorySafetyMarginPercent > 0 ? ", minus a \(Int(appState.settings.memorySafetyMarginPercent))% safety margin" : ""). It isn\u{2019}t the memory free right now.")
                }
                LabeledContent("GPU working set", value: ByteFormatting.string(hardware.effectiveGPUWorkingSetBytes))
                tierRow(.comfortable, range: "Up to \(ByteFormatting.string(budget.comfortableLimitBytes))")
                tierRow(.tight, range: "\(ByteFormatting.string(budget.comfortableLimitBytes)) \u{2013} \(ByteFormatting.string(budget.usableBytes))")
                tierRow(.insufficient, range: "Over \(ByteFormatting.string(budget.usableBytes))")
            } header: {
                Text("Planning")
            } footer: {
                Text("Each model\u{2019}s memory badge compares its estimate with this budget. A badge says whether memory likely fits, not whether the engine supports the model. Lower-precision versions need much less memory.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent {
                    Button("Release Loaded Model") { Task { await appState.imageBackend.unload() } }
                        .disabled(appState.generationQueue.current != nil)
                } label: {
                    Text("Loaded model")
                    Text("After a generation the engine keeps the model in memory so the next run starts quickly. Releasing it frees that memory; the next run loads it again. It\u{2019}s released automatically after the idle time set in Settings.")
                }
            } header: {
                Text("ModelForge")
            }

            Section("Model storage") {
                storageRows
            }

            Section {
                header(hardware)
                DisclosureGroup("Hardware details") {
                    LabeledContent("Chip", value: hardware.chipName)
                    LabeledContent("CPU cores", value: cpuDescription(hardware))
                    LabeledContent("GPU cores", value: hardware.gpuCoreCount.map(String.init) ?? "Unknown")
                    LabeledContent("Unified memory", value: ByteFormatting.string(hardware.totalMemoryBytes))
                    LabeledContent("Model", value: hardware.modelIdentifier)
                    LabeledContent("System", value: hardware.osVersion)
                }
            } header: {
                Text("This Mac")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("My Mac")
        .toolbar {
            ToolbarItem {
                Button {
                    viewModel.refresh(storageDirectory: appState.settings.storageDirectory,
                                      totalMemory: hardware.totalMemoryBytes)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh memory and storage readings")
            }
        }
        .task {
            await viewModel.monitor(
                storageDirectory: { appState.settings.storageDirectory },
                totalMemory: hardware.totalMemoryBytes
            )
        }
    }

    // MARK: Rows

    private func header(_ hardware: HardwareProfile) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tint)
                .frame(width: 56)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(hardware.chipName)
                    .font(.headline)
                Text("\(ByteFormatting.string(hardware.totalMemoryBytes)) unified memory \u{00B7} \(hardware.totalCPUCores)-core CPU" + (hardware.gpuCoreCount.map { " \u{00B7} \($0)-core GPU" } ?? ""))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func memoryInUseRow(total: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("In use right now")
                Spacer()
                if let usage = viewModel.memoryUsage {
                    Text("\(ByteFormatting.string(usage.usedBytes)) of \(ByteFormatting.string(total))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            if let usage = viewModel.memoryUsage {
                UsageBar(fraction: usage.usedFraction, tint: pressureColor(usage.pressure))
                if usage.pressure == .normal {
                    Label("Memory pressure is normal", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.caption)
                    Text("macOS reuses cached memory when apps need it. High occupancy alone does not mean your Mac is running out of RAM.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    memoryDetail("Apps", bytes: usage.appBytes)
                    memoryDetail("Wired · required by macOS", bytes: usage.wiredBytes)
                    memoryDetail("Compressed", bytes: usage.compressedBytes)
                    memoryDetail("File-backed / cache", bytes: usage.cachedBytes)
                    memoryDetail("Free", bytes: usage.freeBytes)
                }.padding(.top, 8)
                if usage.pressure == .warning || usage.pressure == .critical {
                    Label("macOS reports \(usage.pressure == .critical ? "critical" : "elevated") memory pressure. Quit other apps before running large models.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func memoryDetail(_ title: String, bytes: UInt64?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(bytes.map(ByteFormatting.string) ?? "Unavailable").monospacedDigit()
                .gridColumnAlignment(.trailing)
        }.font(.callout)
    }

    private func tierRow(_ tier: CompatibilityTier, range: String) -> some View {
        HStack {
            CompatibilityBadge(tier: tier)
            Spacer()
            Text(range)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var storageRows: some View {
        LabeledContent("Location") {
            HStack(spacing: 6) {
                Text(abbreviatedPath(appState.settings.storageDirectory))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button {
                    revealStorageDirectory()
                } label: {
                    Image(systemName: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show model storage in Finder")
            }
        }
        if let storage = viewModel.storage {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Free on \u{201C}\(storage.volumeName)\u{201D}")
                    Spacer()
                    Text("\(ByteFormatting.string(storage.availableBytes)) of \(ByteFormatting.string(storage.totalBytes))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                UsageBar(fraction: storage.usedFraction,
                         tint: storage.availableBytes < ByteFormatting.gigabytes(20) ? .orange : .accentColor)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Helpers

    private func cpuDescription(_ hardware: HardwareProfile) -> String {
        guard hardware.cpuClusters.count > 1 else { return "\(hardware.totalCPUCores)" }
        let parts = hardware.cpuClusters.map { "\($0.coreCount) \($0.name.lowercased())" }
        return "\(hardware.totalCPUCores) (\(parts.joined(separator: ", ")))"
    }

    private func pressureColor(_ pressure: SystemMemoryUsage.Pressure) -> Color {
        switch pressure {
        case .critical: return .red
        case .warning: return .orange
        case .normal, .unknown: return .accentColor
        }
    }

    private func abbreviatedPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private func revealStorageDirectory() {
        let url = appState.settings.storageDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

#Preview {
    MyMacView()
        .environment(AppState())
        .frame(width: 700, height: 800)
}
