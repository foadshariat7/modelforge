import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// New Training: a five-step guide for people who've never trained a model.
struct TrainingWizardView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: TrainingWizardViewModel
    var onStarted: (TrainingRun) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            stepper
            Divider()
            switch viewModel.step {
            case .pictures, .settings:
                // Form-based steps scroll themselves (a grouped Form inside a ScrollView collapses).
                content
                    .frame(maxWidth: 820, maxHeight: .infinity)
                    .frame(maxWidth: .infinity)
            default:
                ScrollView {
                    content
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(24)
                        .frame(maxWidth: .infinity)
                }
            }
            Divider()
            footer
        }
        .sheet(item: $viewModel.cloudConfirmation) { confirmation in
            CloudConfirmSheet(confirmation: confirmation) { _ in
                Task { if let run = await viewModel.createAndStart() { onStarted(run) } }
            }
        }
    }

    // MARK: Chrome

    private var stepper: some View {
        HStack(spacing: 16) {
            ForEach(TrainingWizardViewModel.Step.allCases, id: \.self) { item in
                let done = item.rawValue < viewModel.step.rawValue
                HStack(spacing: 6) {
                    Image(systemName: done ? "checkmark.circle.fill" : item == viewModel.step ? "circle.inset.filled" : "circle")
                        .foregroundStyle(item.rawValue <= viewModel.step.rawValue ? Color.accentColor : .secondary)
                    Text(item.title).foregroundStyle(item == viewModel.step ? .primary : .secondary)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.title), step \(item.rawValue + 1) of 5\(item == viewModel.step ? ", current" : done ? ", done" : "")")
            }
        }
        .padding(.vertical, 12)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if viewModel.step == .goal {
                Button("Cancel", role: .cancel, action: onCancel)
            } else {
                Button("Back") { viewModel.back() }.disabled(viewModel.isWorking)
            }
            if let problem = viewModel.problemForCurrentStep {
                Text(problem).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            } else if let error = viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            if viewModel.isWorking { ProgressView().controlSize(.small) }
            if viewModel.step == .review {
                Button(viewModel.trainOnCloud ? "Review Cloud Cost\u{2026}" : "Start Training") {
                    if viewModel.trainOnCloud {
                        viewModel.requestCloudConfirmation()
                    } else {
                        Task { if let run = await viewModel.createAndStart() { onStarted(run) } }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isWorking || appState.training.isBusy || (viewModel.trainOnCloud && viewModel.cloudProblem != nil))
                .help(appState.training.isBusy ? "Another run or captioning is in progress." : "")
            } else {
                Button("Continue") { viewModel.next() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.problemForCurrentStep != nil || viewModel.isWorking)
            }
        }
        .padding(14)
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.step {
        case .goal: GoalStep(viewModel: viewModel)
        case .base: BaseStep(viewModel: viewModel)
        case .pictures: PicturesStep(viewModel: viewModel)
        case .settings: SettingsStep(viewModel: viewModel)
        case .review: ReviewStep(viewModel: viewModel)
        }
    }
}

// MARK: - 1. Goal

private struct GoalStep: View {
    @Bindable var viewModel: TrainingWizardViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("What do you want to teach?").font(.title.weight(.semibold))
            Text("Training makes a LoRA: a small add-on file (usually 10–200 MB) that teaches an image model something new. The model itself doesn\u{2019}t change.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(TrainingGoal.allCases) { goal in
                Button { if !goal.isExperimental { viewModel.goal = goal } } label: {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: goal.systemImage).font(.title).frame(width: 40).foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(goal.title).font(.headline)
                                if goal.isExperimental {
                                    Text("Experimental \u{00B7} not available yet").font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(.quaternary, in: Capsule())
                                }
                            }
                            Text(goal.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if viewModel.goal == goal { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).font(.title2) }
                    }
                    .padding(14)
                    .contentShape(Rectangle())
                    .background(viewModel.goal == goal ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(viewModel.goal == goal ? Color.accentColor : Color.secondary.opacity(0.3)))
                }
                .buttonStyle(.plain)
                .disabled(goal.isExperimental)
                .opacity(goal.isExperimental ? 0.55 : 1)
                .accessibilityAddTraits(viewModel.goal == goal ? .isSelected : [])
            }
        }
    }
}

// MARK: - 2. Base model

private struct BaseStep: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: TrainingWizardViewModel

    var body: some View {
        let options = viewModel.baseOptions
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose a base model").font(.title.weight(.semibold))
            Text("The LoRA works with this model (and others of the same family). Memory is for training with the Balanced preset.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if options.isEmpty {
                ContentUnavailableView {
                    Label("No image models yet", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Download an SD 1.5, SDXL or FLUX.1 model to train on.")
                } actions: {
                    Button("Find Models in Discover") { navigate(.discover) }
                }
            }
            ForEach(options) { option in
                Button { if option.problem == nil { viewModel.baseModelID = option.id } } label: {
                    row(option)
                }
                .buttonStyle(.plain)
                .disabled(option.problem != nil)
                .accessibilityAddTraits(viewModel.baseModelID == option.id ? .isSelected : [])
            }
        }
    }

    private func row(_ option: TrainingWizardViewModel.BaseOption) -> some View {
        let selected = viewModel.baseModelID == option.id
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(option.problem == nil ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(option.model.name).font(.headline)
                Text("\(option.model.architecture.title) \u{00B7} \(option.model.variant.label)").font(.caption).foregroundStyle(.secondary)
                if let problem = option.problem {
                    Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let note = option.note {
                    Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let estimate = option.estimate {
                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(ByteFormatting.estimate(estimate.totalBytes)) to train").monospacedDigit().font(.callout)
                    CompatibilityBadge(tier: appState.memoryBudget.tier(forRequiredBytes: estimate.totalBytes), style: .compact)
                }
            }
        }
        .padding(12)
        .contentShape(Rectangle())
        .background(selected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25)))
        .opacity(option.problem == nil ? 1 : 0.6)
    }
}

// MARK: - 3. Pictures

private struct PicturesStep: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: TrainingWizardViewModel
    @State private var dropTargeted = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Add your pictures").font(.title.weight(.semibold))
                    Text(viewModel.goal == .subject
                         ? "10 to 30 pictures of the subject, from different angles, places and lighting. Crop out other people and clutter."
                         : "10 to 30 pictures in the style, of varied subjects so the LoRA learns the style rather than one scene.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    dropZone
                    if !viewModel.candidates.isEmpty { issues }
                }
                .padding(.vertical, 6)
            }
            Section {
                TextField("Trigger word", text: $viewModel.config.trigger, prompt: Text(viewModel.goal.triggerPlaceholder))
                    .accessibilityLabel("Trigger word")
                Text("A made-up word you\u{2019}ll put in prompts to use the LoRA, e.g. \u{201C}\(viewModel.config.trigger.isEmpty ? "mfstyle" : viewModel.config.trigger), a cat on a sofa\u{201D}. Rare words work best.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !viewModel.usable.isEmpty { captioning }
            Section("Rights") {
                Toggle("I own these pictures or have the rights to train on them.", isOn: $viewModel.rightsConfirmed)
                    .accessibilityLabel("I own these pictures or have the rights to train on them")
                if viewModel.goal == .subject {
                    Toggle("If real people are shown, each of them agreed to be used for this. (ModelForge won\u{2019}t train on real people without consent.)",
                           isOn: $viewModel.consentConfirmed)
                        .accessibilityLabel("Everyone shown agreed to be used for this")
                }
            }
            if !viewModel.candidates.isEmpty {
                Section("Pictures and captions") { captionRows }
            }
        }
        .formStyle(.grouped)
    }

    private var dropZone: some View {
        HStack(spacing: 14) {
            Image(systemName: "photo.stack").font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(viewModel.candidates.isEmpty ? "Drop a folder or pictures here" : "\(viewModel.usableCount) pictures ready")
                    .font(.headline)
                Text("JPEG, PNG, HEIC, WebP or TIFF. Captions in matching .txt files are read automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !viewModel.candidates.isEmpty {
                Button("Remove All", role: .destructive) { viewModel.removeAll() }
            }
            Button("Add Pictures\u{2026}") { choose() }
        }
        .padding(16)
        .background(dropTargeted ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6]))
            .foregroundStyle(dropTargeted ? Color.accentColor : .secondary.opacity(0.5)))
        .dropDestination(for: URL.self) { urls, _ in
            Task { await viewModel.add(urls) }
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    private var issues: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(viewModel.issues, id: \.self) { issue in
                Label(issue.message, systemImage: issue.severity == .blocking ? "xmark.octagon" : issue.severity == .warning ? "exclamationmark.triangle" : "info.circle")
                    .foregroundStyle(issue.severity == .info ? Color.secondary : .orange)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var captioning: some View {
        let captioner = appState.training.captioner
        Section {
            switch captioner.state {
            case .ready:
                HStack {
                    Picker("Caption", selection: $viewModel.captionOnlyEmpty) {
                        Text("Pictures without a caption").tag(true)
                        Text("All pictures (replaces captions)").tag(false)
                    }
                    .fixedSize()
                    Spacer()
                    if let progress = appState.training.captioning {
                        ProgressView(value: Double(progress.done), total: Double(max(1, progress.total))).frame(width: 120)
                        Text("\(progress.done) of \(progress.total)").monospacedDigit().font(.caption)
                        Button("Stop") { appState.training.cancelCaptioning() }
                    } else {
                        Button("Write Captions") { Task { await viewModel.autoCaption() } }
                            .disabled(viewModel.captionTargets.isEmpty || appState.training.live != nil)
                    }
                }
            case .downloading(let fraction):
                HStack {
                    Text("Downloading the captioning model\u{2026}")
                    Spacer()
                    ProgressView(value: fraction).frame(width: 160)
                    Text("\(Int(fraction * 100))%").monospacedDigit().font(.caption)
                    Button("Cancel") { captioner.cancel() }
                }
            case .notDownloaded, .failed:
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Write captions automatically")
                        Text("Uses BLIP (Salesforce, BSD-3-Clause license), which runs on this Mac. One-time download of \(ByteFormatting.string(CaptionerModel.totalBytes)).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if case .failed(let message) = captioner.state {
                            Text(message).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Button("Download") { captioner.download() }
                }
            }
        } header: {
            Text("Captions")
        } footer: {
            Text("Describe what\u{2019}s in each picture apart from what you\u{2019}re teaching. For a style, describe the content (\u{201C}a harbor with boats\u{201D}); for a subject, the setting and pose. The trigger word is added for you.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var captionRows: some View {
        ForEach(viewModel.candidates) { candidate in
                let tooSmall = candidate.shortSide < TrainingDataset.minimumShortSide
                HStack(alignment: .top, spacing: 10) {
                    ThumbnailView(url: candidate.url, maxPixels: 160)
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(candidate.url.lastPathComponent) \u{00B7} \(candidate.pixelWidth)\u{00D7}\(candidate.pixelHeight)")
                            .font(.caption).foregroundStyle(tooSmall ? .orange : .secondary).lineLimit(1)
                        TextField("Caption", text: Binding(get: { candidate.caption }, set: { viewModel.setCaption($0, for: candidate.url) }),
                                  prompt: Text("Describe the picture"), axis: .vertical)
                            .lineLimit(1...3)
                            .labelsHidden()
                            .disabled(tooSmall)
                            .accessibilityLabel("Caption for \(candidate.url.lastPathComponent)")
                    }
                    Button { viewModel.remove(candidate) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .accessibilityLabel("Remove \(candidate.url.lastPathComponent)")
                }
                .opacity(tooSmall ? 0.5 : 1)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .folder]
        panel.prompt = "Add"
        panel.message = "Choose pictures or a folder of pictures to train on."
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await viewModel.add(urls) }
    }
}

// MARK: - 4. Settings

private struct SettingsStep: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: TrainingWizardViewModel
    @State private var showAdvanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings").font(.title.weight(.semibold)).padding([.horizontal, .top], 24)
            Form {
                Section {
                    TextField("LoRA name", text: $viewModel.config.name, prompt: Text("e.g. Watercolor style"))
                        .accessibilityLabel("LoRA name")
                    Picker("Preset", selection: Binding(get: { viewModel.config.preset }, set: { viewModel.applyPreset($0) })) {
                        ForEach(TrainingPreset.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(viewModel.config.preset.detail).font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Steps", value: "\(viewModel.config.steps) (\(viewModel.usableCount) pictures)")
                    LabeledContent("LoRA rank", value: "\(viewModel.config.memory.loraRank)")
                }
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) { advanced }
                }
                if let estimate = viewModel.estimate { estimateSection(estimate) }
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder
    private var advanced: some View {
        @Bindable var viewModel = viewModel
        let custom = { viewModel.markCustom() }
        Picker("LoRA rank", selection: $viewModel.config.memory.loraRank) {
            ForEach([4, 8, 16, 32, 64, 128], id: \.self) { Text("\($0)").tag($0) }
        }
        .onChange(of: viewModel.config.memory.loraRank) { custom() }
        .help("Capacity of the LoRA. Higher learns more detail but needs more pictures, memory and disk.")
        Stepper("Alpha: \(viewModel.config.alpha)", value: $viewModel.config.alpha, in: 1...256)
            .onChange(of: viewModel.config.alpha) { custom() }
            .help("Scales the LoRA\u{2019}s effect. Equal to the rank is a safe choice.")
        Picker("Learning rate", selection: $viewModel.config.learningRate) {
            ForEach([2e-5, 5e-5, 1e-4, 2e-4, 4e-4], id: \.self) { Text(String(format: "%.0e", $0)).tag($0) }
        }
        .onChange(of: viewModel.config.learningRate) { custom() }
        .help("How fast it learns. Too high overcooks the LoRA (harsh, repetitive pictures); too low learns little.")
        Stepper("Steps: \(viewModel.config.steps)", value: $viewModel.config.steps, in: 10...20000, step: 50)
            .onChange(of: viewModel.config.steps) { custom() }
        Stepper("Batch size: \(viewModel.config.memory.batchSize)", value: $viewModel.config.memory.batchSize, in: 1...8)
            .onChange(of: viewModel.config.memory.batchSize) { custom() }
            .help("Pictures per step. More is smoother but uses more memory and time per step.")
        Picker("Resolution", selection: $viewModel.config.memory.resolution) {
            ForEach(viewModel.resolutionChoices, id: \.self) { Text("\($0) px").tag($0) }
        }
        .onChange(of: viewModel.config.memory.resolution) { custom() }
        Toggle("Gradient checkpointing (much less memory, a bit slower)", isOn: $viewModel.config.memory.gradientCheckpointing)
            .onChange(of: viewModel.config.memory.gradientCheckpointing) { custom() }
        Picker("Base model precision", selection: $viewModel.config.memory.basePrecision) {
            Text("16-bit (bf16)").tag(PrecisionChoice.half)
            Text("32-bit").tag(PrecisionChoice.full)
        }
        .onChange(of: viewModel.config.memory.basePrecision) { custom() }
        .help("8- and 4-bit base models need training tools that don\u{2019}t run on Apple GPUs yet.")
        Picker("Optimizer", selection: $viewModel.config.memory.optimizer) {
            ForEach(TrainingOptimizer.allCases.filter(\.runsOnMac)) { Text($0.title).tag($0) }
        }
        .onChange(of: viewModel.config.memory.optimizer) { custom() }
        Stepper("Save a checkpoint every \(viewModel.config.saveEvery) steps", value: $viewModel.config.saveEvery, in: 50...5000, step: 50)
            .help("What a crash or quit can lose at most. Pausing always saves.")
        Stepper("Make samples every \(viewModel.config.sampleEvery) steps", value: $viewModel.config.sampleEvery, in: 0...5000, step: 50)
        ForEach(viewModel.config.samplePrompts.indices, id: \.self) { index in
            TextField("Sample prompt \(index + 1)", text: $viewModel.config.samplePrompts[index])
        }
        Toggle("Also learn from mirrored pictures", isOn: $viewModel.config.flip)
            .help("Doubles the pictures for free. Turn off for subjects with text or asymmetric details.")
    }

    @ViewBuilder
    private func estimateSection(_ estimate: TrainingEstimate) -> some View {
        Section {
            ForEach(estimate.lines, id: \.self) { line in
                LabeledContent(line.label) { Text(ByteFormatting.string(line.bytes)).monospacedDigit() }
                    .font(.callout)
            }
            HStack {
                Text("Memory to train").font(.headline)
                Spacer()
                Text("\(ByteFormatting.estimate(estimate.totalBytes))").font(.headline).monospacedDigit()
                CompatibilityBadge(tier: appState.memoryBudget.tier(forRequiredBytes: estimate.totalBytes))
            }
            Text("\(MemoryEstimator.formatParameters(estimate.trainableParameters)) trainable parameters \u{00B7} \(estimate.confidence.title) \u{00B7} this Mac has \(ByteFormatting.string(appState.memoryBudget.usableBytes)) for AI")
                .font(.caption).foregroundStyle(.secondary)
            if let seconds = viewModel.estimatedSeconds {
                LabeledContent("Time (rough)", value: TrainingRunView.duration(seconds))
            }
        } header: {
            Text("Estimate")
        }
    }
}

// MARK: - 5. Review

private struct ReviewStep: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: TrainingWizardViewModel

    var body: some View {
        let power = appState.training.power
        VStack(alignment: .leading, spacing: 16) {
            Text("Ready to train").font(.title.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                row("LoRA", viewModel.config.name)
                row("Teaches", viewModel.goal.title.replacingOccurrences(of: "Teach ", with: ""))
                row("Base model", viewModel.base.map { "\($0.name) (\($0.architecture.title))" } ?? "\u{2014}")
                row("Pictures", "\(viewModel.usableCount)\(viewModel.config.flip ? " (+ mirrored)" : "")")
                row("Trigger word", viewModel.config.trigger)
                row("Preset", "\(viewModel.config.preset.title): \(viewModel.config.steps) steps, rank \(viewModel.config.memory.loraRank), \(viewModel.config.memory.resolution) px")
                if let estimate = viewModel.estimate {
                    GridRow {
                        Text("Memory").foregroundStyle(.secondary)
                        HStack {
                            Text("\(ByteFormatting.estimate(estimate.totalBytes))").monospacedDigit()
                            CompatibilityBadge(tier: appState.memoryBudget.tier(forRequiredBytes: estimate.totalBytes), style: .compact)
                        }
                    }
                }
                if let seconds = viewModel.estimatedSeconds { row("Time (rough)", TrainingRunView.duration(seconds)) }
            }
            .padding(16)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))

            if viewModel.cloudEnabled { trainOn }

            VStack(alignment: .leading, spacing: 8) {
                if viewModel.tier == .insufficient, !viewModel.trainOnCloud {
                    Label("This probably won\u{2019}t fit in memory. Go back and lower the resolution, batch size or rank, or turn on gradient checkpointing.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if power.hasBattery {
                    Label(power.onBattery ? "You\u{2019}re on battery. Plug in: training runs the GPU flat out and would drain it quickly."
                                          : "Keep your Mac plugged in. It will get warm and the fans may run; that\u{2019}s normal.",
                          systemImage: power.onBattery ? "battery.25" : "powerplug")
                        .foregroundStyle(power.onBattery ? .orange : .secondary)
                }
                Label("Your Mac won\u{2019}t go to sleep while training (the display still can). You can pause any time and resume later, even after quitting.",
                      systemImage: "moon.zzz").foregroundStyle(.secondary)
                Label("Everything stays on this Mac. Nothing is uploaded.", systemImage: "lock.shield").foregroundStyle(.secondary)
                if appState.generationQueue.current != nil {
                    Label("A generation is running. Start training after it finishes.", systemImage: "hourglass").foregroundStyle(.orange)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    @ViewBuilder
    private var trainOn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Train on", selection: $viewModel.trainOnCloud) {
                Text("This Mac").tag(false)
                Text("A rented cloud GPU").tag(true)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            if viewModel.trainOnCloud {
                if let problem = viewModel.cloudProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else {
                    Picker("GPU", selection: Binding(get: { viewModel.cloudGPU?.id }, set: { viewModel.cloudGPUID = $0 })) {
                        ForEach(viewModel.cloudGPUs) { gpu in
                            Text("\(gpu.name), \(gpu.memoryGB) GB \u{00B7} \(SpendLimits.usd(gpu.pricePerHour(secure: appState.settings.cloudSecure) ?? 0))/h").tag(Optional(gpu.id))
                        }
                    }
                    .fixedSize()
                    if let estimate = viewModel.cloudEstimate {
                        Text("About \(TrainingRunView.duration(estimate.seconds)) and \(SpendLimits.usd(estimate.usd)) on RunPod (rough). Your Mac stays free while it trains; keep ModelForge open to follow along.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}
