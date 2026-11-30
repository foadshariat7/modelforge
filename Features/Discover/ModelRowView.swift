import SwiftUI

/// One search result: identity on the left; on the right, whether the engine is expected to run
/// it and, separately, whether it likely fits in memory.
struct ModelRowView: View {
    let model: ModelDescriptor
    let state: DiscoverViewModel.ReportState?
    let budget: MemoryBudget
    var onRetry: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name)
                        .font(.headline)
                        .lineLimit(1)
                    if model.gated != .open {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(model.source == .civitai ? "Early access: only the creator\u{2019}s supporters can download it for now" : "Gated: accept the license on Hugging Face to download")
                            .accessibilityLabel("Gated model")
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // Always present (blank while loading) so the row's height doesn't
                // change after the list has measured it, which clipped this line.
                Text(detailsLine ?? " ")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)
            memoryColumn
                .frame(minWidth: 150, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var memoryColumn: some View {
        switch state {
        case .loaded(_, let report)? where report.isLoRA:
            VStack(alignment: .trailing, spacing: 3) {
                Text("LoRA \u{00B7} +\(ByteFormatting.string(report.variants.first?.storedWeightBytes ?? 0))")
                    .font(.body.weight(.semibold)).monospacedDigit()
                Text(report.architecture == .unknown ? "Unknown base model" : "For \(report.architecture.title)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .help("A LoRA adds a style or subject to a base model. It adds about this much memory to the base model\u{2019}s needs.")
        case .loaded(let descriptor, let report)?:
            if let summary = ModelEstimateSummary(descriptor: descriptor, report: report, budget: budget) {
                let media = descriptor.task?.mediaKind ?? report.architecture.mediaKind
                VStack(alignment: .trailing, spacing: 3) {
                    // Runtime support and memory are separate facts, shown separately.
                    SupportLabel(prediction: SupportPrediction.predict(descriptor: descriptor, architecture: report.architecture, mediaKind: media,
                                                                       variant: summary.variant))
                    MemoryRequirementView(
                        estimate: summary.estimate, budget: budget,
                        suggestion: MemoryAdvice.suggestion(
                            report: report, currentVariant: summary.variantIndex, mediaKind: media,
                            settings: .defaults(for: report.architecture, mediaKind: media, modelName: descriptor.name), budget: budget)
                    )
                }
            } else {
                Text("No weights found")
                    .font(.caption).foregroundStyle(.secondary)
                    .help(report.sourceDescription)
            }
        case .failed(let message)?:
            Button {
                onRetry()
            } label: {
                Label("Retry", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help(message)
        case .loading?, nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Estimating\u{2026}").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityLabel("Estimating memory")
        }
    }

    private var symbol: String {
        switch model.task?.mediaKind {
        case .image?: return "photo"
        case .video?: return "film"
        case .audio?: return "waveform"
        case nil: return "cube"
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let author = model.author { parts.append(author) }
        if let architecture = resolvedArchitecture, architecture != .unknown { parts.append(architecture.title) }
        if let downloads = model.downloads { parts.append("\u{2193} \(downloads.formatted(.number.notation(.compactName)))") }
        if let likes = model.likes { parts.append("\u{2665} \(likes.formatted(.number.notation(.compactName)))") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var resolvedArchitecture: ModelArchitecture? {
        if case .loaded(_, let report)? = state { return report.architecture }
        return model.architecture
    }

    /// "Disk 31.4 GB · bf16 · 3 variants"
    private var detailsLine: String? {
        guard case .loaded(let descriptor, let report)? = state,
              let summary = ModelEstimateSummary(descriptor: descriptor, report: report, budget: budget)
        else { return nil }
        var parts = ["Download \(ByteFormatting.string(summary.variant.diskBytes))", summary.variant.precisionLabel]
        if report.variants.count > 1 { parts.append("\(report.variants.count) versions") }
        if descriptor.containsPickleFiles { parts.append("\u{26A0}\u{FE0E} pickle format") }
        return parts.joined(separator: " \u{00B7} ")
    }
}

/// "Expected to run" / "Not supported" with a symbol, never color alone. Predicted from the
/// family and files before download; the Library confirms it once the files are on disk.
struct SupportLabel: View {
    let prediction: SupportPrediction

    var body: some View {
        switch prediction {
        case .expected:
            Label("Expected to run", systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(.secondary)
                .help("ModelForge\u{2019}s engine supports this family and file layout. Confirmed after download.")
        case .unsupported(let reason):
            Label("Not supported", systemImage: "nosign")
                .font(.caption).foregroundStyle(.orange)
                .help(reason)
                .accessibilityHint(reason)
        case .unknown:
            Label("Support unknown", systemImage: "questionmark.circle")
                .font(.caption).foregroundStyle(.secondary)
                .help("ModelForge can\u{2019}t tell this model\u{2019}s family from its files.")
        }
    }
}
