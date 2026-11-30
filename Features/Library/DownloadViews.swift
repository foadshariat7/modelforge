import SwiftUI

extension DownloadRequest {
    /// Builds a request for `variant`, choosing files and destination.
    static func make(descriptor: ModelDescriptor, variant: WeightsVariant, architecture: ModelArchitecture,
                     storage: URL, replacing: InstalledModel? = nil) -> DownloadRequest {
        DownloadRequest(
            id: UUID(),
            descriptor: descriptor,
            variant: variant,
            architecture: architecture,
            files: DownloadPlanner.files(for: variant, in: descriptor),
            destination: DownloadPlanner.destination(storage: storage, descriptor: descriptor, variant: variant).appendingPathComponent(replacing == nil ? "current" : "revision-\(UUID().uuidString)", isDirectory: true),
            createdAt: .now,
            replacesInstalledID: replacing?.id
        )
    }
}

/// Shown before every download: what, how big, where, the license, and safety checks.
struct DownloadConfirmationSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let request: DownloadRequest
    let estimate: MemoryEstimate?
    @State private var acceptedPickleRisk = false

    var body: some View {
        let budget = appState.memoryBudget
        let (space, available) = appState.downloads.spaceCheck(for: request)
        let reusable = appState.downloads.reusableBytes(for: request)
        let needsPickleConsent = request.files.contains { $0.format.canExecuteCode }
        let missingToken = request.descriptor.gated != .open && request.descriptor.source == .huggingFace
            && appState.credentials.huggingFaceToken == nil
        let earlyAccess = request.descriptor.gated != .open && request.descriptor.source == .civitai
        let unverified = request.descriptor.source == .url

        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Download \(request.descriptor.name)?").font(.title2.weight(.semibold))
                Text(request.variant.label).foregroundStyle(.secondary)
            }

            Form {
                LabeledContent("Download size", value: ByteFormatting.string(request.totalBytes > reusable ? request.totalBytes - reusable : 0))
                if reusable > 0 {
                    Label("\(ByteFormatting.string(reusable)) is already in your Hugging Face cache and will be reused without using extra space.",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.callout)
                }
                LabeledContent("Files", value: "\(request.files.count)")
                LabeledContent("Save to") {
                    Text((request.destination.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                }
                LabeledContent("Free space", value: ByteFormatting.string(available))
                spaceMessage(space)

                if request.variant.isLoRA {
                    LabeledContent("Adds to memory", value: ByteFormatting.estimate(request.variant.storedWeightBytes))
                        .help("A LoRA runs with a base model of the same family and adds this much to its memory.")
                } else if let estimate {
                    LabeledContent("Memory to run") {
                        HStack {
                            Text(ByteFormatting.estimate(estimate.recommendedBytes)).monospacedDigit()
                            CompatibilityBadge(tier: budget.tier(for: estimate))
                        }
                    }
                }

                if let license = request.descriptor.license {
                    LabeledContent("License") {
                        if let url = license.url { Link(license.displayName, destination: url) } else { Text(license.displayName) }
                    }
                    Text("By downloading, you agree to follow this model\u{2019}s license.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if earlyAccess {
                    Label("This version is in early access on Civitai. The download only works if your Civitai account has access; add your API key in Settings.",
                          systemImage: "lock.fill")
                        .foregroundStyle(.orange).font(.callout)
                }
                if unverified {
                    Label("Files from a direct link have no published checksum, so only their size is checked. Download from sites you trust.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if missingToken {
                    Label("This model is gated. Accept its license on Hugging Face and add your token in Settings, or the download will fail.",
                          systemImage: "lock.fill")
                        .foregroundStyle(.orange).font(.callout)
                }

                if needsPickleConsent {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("This version uses pickle files (.ckpt/.bin/.pt). Loading them can run arbitrary code on your Mac. Prefer a safetensors version if one exists.",
                              systemImage: "exclamationmark.shield.fill")
                            .foregroundStyle(.red).font(.callout)
                        Toggle("I trust this source and want to download it anyway", isOn: $acceptedPickleRisk)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Download") {
                    appState.downloads.enqueue(request)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isInsufficient(space) || (needsPickleConsent && !acceptedPickleRisk))
            }
        }
        .padding(20)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func spaceMessage(_ check: DiskSpaceCheck) -> some View {
        switch check {
        case .ok:
            EmptyView()
        case .tight(let remaining):
            Label("Only \(ByteFormatting.string(remaining)) will be left free afterwards.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).font(.callout)
        case .insufficient(let short):
            Label("Not enough space: free up \(ByteFormatting.string(short)) or choose another models folder in Settings.",
                  systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.callout)
        }
    }

    private func isInsufficient(_ check: DiskSpaceCheck) -> Bool {
        if case .insufficient = check { return true }
        return false
    }
}

/// One download with progress, speed, ETA and controls.
struct DownloadRowView: View {
    @Environment(AppState.self) private var appState
    let job: DownloadManager.Job

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(iconColor)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(job.request.descriptor.name).font(.headline).lineLimit(1)
                    Text(job.request.variant.label).foregroundStyle(.secondary).lineLimit(1)
                }
                if job.state != .completed {
                    ProgressView(value: job.fraction)
                        .progressViewStyle(.linear)
                        .tint(isFailed ? .red : .accentColor)
                }
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(isFailed ? .red : .secondary)
                    .monospacedDigit()
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var controls: some View {
        let downloads = appState.downloads
        HStack(spacing: 4) {
            switch job.state {
            case .running, .queued:
                Button { downloads.pause(job) } label: { Image(systemName: "pause.circle") }
                    .help("Pause").accessibilityLabel("Pause download")
            case .paused:
                Button { downloads.resume(job) } label: { Image(systemName: "play.circle") }
                    .help("Resume").accessibilityLabel("Resume download")
            case .failed:
                Button { downloads.resume(job) } label: { Image(systemName: "arrow.clockwise.circle") }
                    .help("Retry").accessibilityLabel("Retry download")
            case .completed:
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([job.request.destination])
                } label: { Image(systemName: "magnifyingglass.circle") }
                    .help("Show in Finder").accessibilityLabel("Show in Finder")
            }
            if job.state != .completed {
                Button(role: .destructive) { downloads.cancel(job) } label: { Image(systemName: "xmark.circle") }
                    .help("Cancel and delete partial files").accessibilityLabel("Cancel download")
            }
        }
        .buttonStyle(.borderless)
        .font(.title3)
    }

    private var isFailed: Bool { if case .failed = job.state { return true } else { return false } }

    private var icon: String {
        switch job.state {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .paused: return "pause.circle.fill"
        default: return "arrow.down.circle"
        }
    }

    private var iconColor: Color {
        switch job.state {
        case .completed: return .green
        case .failed: return .red
        default: return .secondary
        }
    }

    private var statusText: String {
        let done = ByteFormatting.string(UInt64(max(0, job.completedBytes)))
        let total = ByteFormatting.string(UInt64(job.totalBytes))
        switch job.state {
        case .queued: return "Waiting \u{00B7} \(done) of \(total)"
        case .paused: return "Paused \u{00B7} \(done) of \(total)"
        case .failed(let message): return message
        case .completed:
            return job.reusedBytes > 0
                ? "Done \u{00B7} \(ByteFormatting.string(UInt64(job.reusedBytes))) reused from the Hugging Face cache"
                : "Done \u{00B7} \(total)"
        case .running:
            var parts = ["\(done) of \(total)"]
            if job.bytesPerSecond > 0 { parts.append("\(ByteFormatting.string(UInt64(job.bytesPerSecond)))/s") }
            if let eta = job.secondsRemaining { parts.append(Self.formatETA(eta)) }
            return parts.joined(separator: " \u{00B7} ")
        }
    }

    static func formatETA(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.maximumUnitCount = 2
        return (formatter.string(from: seconds) ?? "") + " left"
    }
}
