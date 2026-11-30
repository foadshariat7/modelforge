import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

/// One training run: live progress, loss chart, sample pictures, controls and the result.
struct TrainingRunView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    let run: TrainingRun
    var onDuplicated: (TrainingRun) -> Void
    var onDeleted: () -> Void
    @State private var confirmCancel = false
    @State private var confirmDelete = false
    @State private var showingUpload = false
    @State private var actionError: String?

    private var service: TrainingService { appState.training }
    private var live: TrainingService.Live? { service.live?.runID == run.id ? service.live : nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let live { progress(live) } else { statusMessage }
                actions
                lossChart
                samples
                details
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .confirmationDialog("Cancel training and discard progress?", isPresented: $confirmCancel) {
            Button("Discard Progress", role: .destructive) { service.cancel() }
            Button("Keep Training", role: .cancel) {}
        } message: {
            Text("Nothing is saved after the last checkpoint. To keep what it learned so far, use Stop & Save instead.")
        }
        .confirmationDialog("Delete \u{201C}\(run.name)\u{201D}?", isPresented: $confirmDelete) {
            Button("Move to Trash", role: .destructive) {
                do { try service.delete(run); onDeleted() } catch { actionError = error.localizedDescription }
            }
        } message: {
            Text("Its prepared pictures, samples and checkpoints go to the Trash. \(run.loraModelID != nil ? "The LoRA stays in your Library." : "")")
        }
        .sheet(isPresented: $showingUpload) { HuggingFaceUploadSheet(run: run) }
    }

    // MARK: Header & progress

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(run.name).font(.largeTitle.weight(.semibold))
                StatusChip(status: run.status)
            }
            Text("\(run.architecture.title) LoRA on \(run.baseModelName) \u{00B7} \(run.items.count) pictures \u{00B7} started \(run.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .foregroundStyle(.secondary)
        }
    }

    private func progress(_ live: TrainingService.Live) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(live.phaseTitle).font(.headline)
                Spacer()
                if let remaining = live.secondsRemaining {
                    Text("About \(Self.duration(remaining)) left").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            ProgressView(value: Double(live.step), total: Double(max(1, live.total)))
                .accessibilityLabel("Training progress")
                .accessibilityValue("Step \(live.step) of \(live.total)")
            HStack(spacing: 18) {
                Text("Step \(live.step) of \(live.total)").monospacedDigit()
                if let loss = live.loss { Text("Loss \(String(format: "%.4f", loss))").monospacedDigit() }
                if let rate = live.secondsPerStep { Text(String(format: "%.2f s/step", rate)).monospacedDigit() }
                Spacer()
                Text("Memory \(ByteFormatting.string(live.memoryCurrent)) (peak \(ByteFormatting.string(live.memoryPeak)), estimate \(ByteFormatting.estimate(UInt64(max(0, run.estimatedBytes)))))")
                    .monospacedDigit()
            }
            .font(.callout).foregroundStyle(.secondary)
            powerNotes
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var powerNotes: some View {
        let power = service.power
        VStack(alignment: .leading, spacing: 4) {
            if power.isPreventingSleep {
                Label("Keeping your Mac awake until training ends.", systemImage: "moon.zzz").foregroundStyle(.secondary)
            }
            if power.onBattery {
                Label("On battery: plug in, or pause to save power.", systemImage: "battery.25").foregroundStyle(.orange)
            }
            if power.isHot {
                Label("\(power.thermalTitle). Training continues more slowly; pausing lets it cool down.", systemImage: "thermometer.high")
                    .foregroundStyle(.orange)
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private var statusMessage: some View {
        switch run.status {
        case .completed:
            Label("Finished \(run.step) steps in \(Self.duration(run.trainingSeconds)). Peak memory \(ByteFormatting.string(UInt64(max(0, run.peakMemoryBytes)))) (estimate \(ByteFormatting.estimate(UInt64(max(0, run.estimatedBytes))))).",
                  systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .stopped:
            Label("Stopped at step \(run.step) of \(run.totalSteps). The LoRA was saved as it was.", systemImage: "stop.circle")
        case .paused:
            Label("Paused at step \(run.step) of \(run.totalSteps). Resume continues from there.", systemImage: "pause.circle")
        case .cancelled:
            Label("Cancelled.", systemImage: "xmark.circle").foregroundStyle(.secondary)
        case .draft:
            Label("Not started yet.", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .failed:
            Label("Training stopped with an error.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .preparing, .running:
            Label("Starting\u{2026}", systemImage: "hourglass")
        }
        if let message = run.errorMessage ?? actionError {
            Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 10) {
            if live != nil {
                Button("Pause", systemImage: "pause.fill") { service.pause() }
                    .help("Saves a checkpoint and stops. Resume later, even after quitting.")
                Button("Stop & Save", systemImage: "stop.fill") { service.stopAndSave() }
                    .help("Ends training now and saves the LoRA as it is.")
                Button("Cancel", role: .destructive) { confirmCancel = true }
            } else {
                let resumable = (run.status.canResume || run.status == .cancelled) && run.hasCheckpoint && run.step < run.totalSteps
                let restartable = (run.status == .failed || run.status == .cancelled || run.status == .paused) && !run.hasCheckpoint
                if run.status == .draft || resumable || restartable {
                    Button(run.status == .draft ? "Start Training" : resumable ? "Resume" : "Start Again", systemImage: "play.fill") {
                        actionError = nil
                        service.launch(run)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(service.isBusy)
                }
                if let loraID = run.loraModelID, appState.library.model(id: loraID) != nil {
                    Button("Use in Image", systemImage: "photo") {
                        appState.pendingImageLoRA = (run.baseModelID, loraID)
                        navigate(.image)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Export\u{2026}", systemImage: "square.and.arrow.up") { export() }
                    Button("Upload to Hugging Face\u{2026}") { showingUpload = true }
                }
                Menu {
                    Button("Train Again with Changes") {
                        do { onDuplicated(try service.duplicate(run)) } catch { actionError = error.localizedDescription }
                    }
                    Button("Show Files in Finder") { NSWorkspace.shared.activateFileViewerSelecting([run.folder]) }
                    Divider()
                    Button("Delete Run\u{2026}", role: .destructive) { confirmDelete = true }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .fixedSize()
            }
        }
    }

    private func export() {
        guard let file = service.loraFile(of: run) else { actionError = "The LoRA file is missing from the Library."; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
        panel.allowedContentTypes = [.init(filenameExtension: "safetensors") ?? .data]
        panel.message = "Export the LoRA as a .safetensors file (works in ComfyUI, diffusers and most other tools)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try FileManager.default.copyItem(at: file, to: url)
        } catch {
            actionError = "Export failed: \(error.localizedDescription)"
        }
    }

    // MARK: Loss chart

    @ViewBuilder
    private var lossChart: some View {
        let losses = service.losses(of: run)
        if losses.count > 1 {
            let raw = LossSmoothing.downsample(losses)
            let smooth = LossSmoothing.downsample(LossSmoothing.ema(losses))
            VStack(alignment: .leading, spacing: 6) {
                Text("Loss").font(.headline)
                Chart {
                    ForEach(raw, id: \.step) { point in
                        LineMark(x: .value("Step", point.step), y: .value("Loss", point.value), series: .value("Series", "Per step"))
                            .foregroundStyle(Color.accentColor.opacity(0.25))
                    }
                    ForEach(smooth, id: \.step) { point in
                        LineMark(x: .value("Step", point.step), y: .value("Loss", point.value), series: .value("Series", "Average"))
                            .foregroundStyle(Color.accentColor)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                }
                .chartXAxisLabel("Step")
                .frame(height: 180)
                .accessibilityLabel("Loss chart")
                .accessibilityValue("Average loss \(String(format: "%.3f", smooth.last?.value ?? 0)) at step \(smooth.last?.step ?? 0)")
                Text("Loss jumps around from step to step; the line that matters is the average. A flat average is normal for LoRAs: judge by the samples.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Samples

    @ViewBuilder
    private var samples: some View {
        let groups = Dictionary(grouping: run.samples, by: \.step).sorted { $0.key > $1.key }
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Samples").font(.headline)
                Text("The same prompts and seed at each checkpoint, so you can see what it learned. Step 0 is before training.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(groups, id: \.key) { step, items in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(step == 0 ? "Before training" : "Step \(step)").font(.subheadline).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            ForEach(items, id: \.path) { sample in
                                let url = run.folder.appendingPathComponent(sample.path)
                                ThumbnailView(url: url, maxPixels: 512)
                                    .frame(width: 180, height: 180)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
                                    .help("Double-click to open")
                                    .accessibilityLabel("Sample at step \(step)")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Details

    @ViewBuilder
    private var details: some View {
        if let config = run.config {
            DisclosureGroup("Settings and pictures") {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    detail("Trigger word", config.trigger)
                    detail("Preset", config.preset.title)
                    detail("Steps", "\(config.steps)")
                    detail("Rank / alpha", "\(config.memory.loraRank) / \(config.alpha)")
                    detail("Learning rate", String(format: "%.0e", config.learningRate))
                    detail("Resolution", "\(config.memory.resolution) px, batch \(config.memory.batchSize)")
                    detail("Gradient checkpointing", config.memory.gradientCheckpointing ? "On" : "Off")
                    detail("Optimizer", config.memory.optimizer.title)
                    detail("Checkpoints / samples", "every \(config.saveEvery) / \(config.sampleEvery) steps")
                }
                .font(.callout)
                .padding(.vertical, 6)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(run.items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            ThumbnailView(url: run.folder.appendingPathComponent(item.preparedPath), maxPixels: 240)
                                .frame(width: 120, height: 120)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(item.caption.isEmpty ? "No caption" : item.caption).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(width: 120)
                    }
                }
            }
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    /// "2 h 5 min", "12 min", "40 s".
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(1, total)) s" }
        let minutes = (total + 30) / 60
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

struct StatusChip: View {
    let status: TrainingRun.Status

    var body: some View {
        Text(status.title)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch status {
        case .completed: return .green
        case .running, .preparing: return .accentColor
        case .paused, .stopped: return .orange
        case .failed: return .red
        case .draft, .cancelled: return .secondary
        }
    }
}
