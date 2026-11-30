import SwiftUI

// Pieces shared by the Image, Video and Audio workspaces.

extension CloudRunModel {
    /// Where the next run happens, in words: "This Mac" or the chosen provider.
    var targetSummary: String {
        target == .cloud ? (selectedChoice?.title ?? "Cloud") : RunTarget.local.title
    }
}

/// The selected model's two separate facts: can it run here, and does it likely fit in memory.
/// Kept apart so a memory badge never reads as a promise that the engine supports the model.
struct ModelFacts: View {
    let support: BackendSupport?
    let estimate: MemoryEstimate?
    let budget: MemoryBudget
    let suggestion: String?
    let tier: CompatibilityTier?

    var body: some View {
        switch support {
        case .unsupported(let reason)?:
            StatusNotice(text: reason, tone: .caution)
                .font(.caption)
        case .supported?:
            LabeledContent("Runtime") {
                Label("Runs on this Mac", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            // No memory badge for files the engine can't run: the estimate would mean nothing.
            if let estimate {
                LabeledContent("Memory") {
                    MemoryRequirementView(estimate: estimate, budget: budget, suggestion: suggestion)
                }
                if let tier, tier != .comfortable, let suggestion {
                    Text(suggestion).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case nil:
            EmptyView()
        }
    }
}

/// A multiline prompt field with a visible label, example text while empty, and a stable height.
struct PromptEditor: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused(focus)
                .accessibilityLabel(label)
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 120, maxHeight: 220)
    }
}

/// The running job's stage and progress, as a bar along the bottom of the canvas so the
/// previous result or preview stays visible. Never shows a percentage it doesn't know.
struct JobProgressBar: View {
    let job: GenerationQueue.Job
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: StudioTokens.Space.s) {
            if let fraction {
                ProgressView(value: fraction).frame(maxWidth: 220)
            } else {
                ProgressView().controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(stage).font(.callout.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
            Spacer(minLength: StudioTokens.Space.s)
            if job.cancelRequested {
                Text("Stopping\u{2026}").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Cancel", action: cancel)
            }
        }
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.s)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: StudioTokens.tileRadius))
        .accessibilityElement(children: .combine)
    }

    private var fraction: Double? {
        guard case .generating = job.state, job.phase == nil, job.totalSteps > 0, job.step > 0 else { return nil }
        return Double(job.step) / Double(job.totalSteps)
    }

    private var stage: String {
        if let status = job.statusText, job.step == 0 { return status }
        switch job.state {
        case .queued: return "Queued"
        case .startingEngine: return "Starting the engine\u{2026}"
        case .loadingModel: return "Loading the model\u{2026}"
        case .generating where job.phase == "decoding": return "Decoding\u{2026}"
        case .generating where job.phase == "encoding": return "Encoding the video\u{2026}"
        case .generating: return "Generating"
        default: return ""
        }
    }

    private var detail: String? {
        if let cloud = job.cloud, job.step == 0 {
            return "\(cloud.provider.title) \u{00B7} estimated \(SpendLimits.usd(cloud.estimate.usd))"
        }
        switch job.state {
        case .loadingModel: return "The first run of a model takes longer."
        case .generating where job.phase == "decoding": return job.videoRequest.map { "\($0.frames) frames" }
        case .generating where job.phase == nil && job.step > 0:
            var text = "Step \(job.step) of \(job.totalSteps)"
            if let eta = job.secondsRemaining { text += " \u{00B7} \(DownloadRowView.formatETA(eta))" }
            return text
        default: return nil
        }
    }
}

/// "Up next": jobs waiting behind the current one, each removable.
struct PendingJobsList: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let pending = appState.generationQueue.pending
        if !pending.isEmpty {
            VStack(alignment: .leading, spacing: StudioTokens.Space.xxs) {
                Text("Up next (\(pending.count))").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(pending) { job in
                    HStack {
                        Image(systemName: job.kind == .audio ? "waveform" : job.kind == .video ? "film" : "photo")
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(job.payload.prompt).lineLimit(1)
                        Text("\(job.payload.summary) \u{00B7} \(job.model.name)").foregroundStyle(.secondary).lineLimit(1)
                        if let workflow = job.origin.workflowName {
                            Text("From workflow \u{201C}\(workflow)\u{201D}").foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { appState.generationQueue.cancel(job) } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove from queue").help("Remove from queue")
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, StudioTokens.Space.m)
            .padding(.vertical, StudioTokens.Space.xs)
        }
    }
}

/// A canceled run: says so plainly (never looks like a finished result) and keeps settings.
struct CanceledNotice: View {
    let dismiss: () -> Void
    var body: some View {
        HStack {
            StatusNotice(text: "Generation canceled. Your prompt and settings are unchanged.", tone: .info)
            Spacer()
            Button("Dismiss", action: dismiss).buttonStyle(.borderless)
        }
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.xs)
        .background(StudioTheme.panel)
    }
}
