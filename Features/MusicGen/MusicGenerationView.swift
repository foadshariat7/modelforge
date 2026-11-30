import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Audio workspace (music and sound): the waveform player in the center, controls in the
/// inspector on the right, Generate pinned below them.
struct MusicGenerationView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let viewModel = appState.audioWorkspace()
        MusicWorkspace(viewModel: viewModel)
            .navigationTitle("Audio")
            .onAppear { viewModel.consumePendingReuse() }
    }
}

private struct MusicWorkspace: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: MusicGenerationViewModel
    @State private var showingImporter = false
    @FocusState private var promptFocused: Bool
    @AppStorage("audio.advancedExpanded") private var advancedExpanded = false

    var body: some View {
        let queue = appState.generationQueue
        WorkspaceShell {
            canvas
        } inspector: {
            settings
        } footer: {
            GenerationActionBar(summary: viewModel.runSummary, blocker: viewModel.generateBlocker,
                                queueBusy: queue.current != nil, canCancel: queue.current(.audio) != nil,
                                generate: { viewModel.generate() }, cancel: { viewModel.cancelCurrent() })
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let record = viewModel.displayedRecord, queue.current(.audio) == nil {
                    Button { NSWorkspace.shared.activateFileViewerSelecting(record.files) } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    .help("Show the audio files in Finder")
                }
                Button { Task { await appState.imageBackend.unload() } } label: {
                    Label("Release Loaded Model", systemImage: "memorychip")
                }
                .disabled(queue.current != nil)
                .help("Free the memory the loaded model uses. The next generation loads it again.")
            }
        }
        .trashConfirmation($viewModel.pendingDelete) { viewModel.recordsDeleted($0) }
        .alert("This may not fit in memory", isPresented: Binding(get: { viewModel.memoryWarning != nil },
                                                                  set: { if !$0 { viewModel.memoryWarning = nil } })) {
            Button("Generate Anyway", role: .destructive) { viewModel.generate(confirmed: true) }
            if appState.settings.cloudEnabled {
                Button("Run in the Cloud\u{2026}") { viewModel.cloudRun.target = .cloud }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(viewModel.memoryWarning ?? "")
        }
        .sheet(item: Binding(get: { viewModel.cloudRun.confirmation }, set: { viewModel.cloudRun.confirmation = $0 })) { confirmation in
            CloudConfirmSheet(confirmation: confirmation) { viewModel.enqueueCloud($0) }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                viewModel.setReferenceAudio(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
    }

    // MARK: Inspector

    private var settings: some View {
        Form {
            Section("Model") {
                if viewModel.availableModels.isEmpty {
                    Text("No audio models installed yet. MusicGen Small is a good first choice.").foregroundStyle(.secondary)
                    Button("Browse Models") { navigate(.discover) }
                } else {
                    Picker("Model", selection: $viewModel.selectedModelID) {
                        ForEach(viewModel.availableModels) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    ModelFacts(support: viewModel.support, estimate: viewModel.estimate, budget: appState.memoryBudget,
                               suggestion: nil, tier: viewModel.estimate.map(appState.memoryBudget.tier(for:)))
                }
            }

            Section("Prompt") {
                PromptEditor(label: "Prompt", placeholder: "e.g. lo-fi hip hop beat with warm piano and vinyl crackle, 80 BPM",
                             text: $viewModel.request.prompt, focus: $promptFocused)
                if viewModel.supportsNegativePrompt {
                    DisclosureGroup("Avoid") {
                        TextField("What to avoid", text: $viewModel.request.negativePrompt, axis: .vertical).lineLimit(1...3)
                    }
                }
            }

            Section("Output") {
                LabeledContent("Duration") {
                    HStack {
                        Slider(value: $viewModel.request.durationSeconds, in: 1...viewModel.maxDuration, step: 1).labelsHidden()
                            .accessibilityLabel("Duration").accessibilityValue("\(Int(viewModel.request.durationSeconds)) seconds")
                        Text("\(Int(viewModel.request.durationSeconds)) s").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                Stepper("Variations: \(viewModel.request.count)", value: $viewModel.request.count, in: 1...4)
                Picker("Format", selection: $viewModel.request.format) {
                    ForEach(AudioFormat.allCases) { Text($0.title).tag($0) }
                }
            }

            Section("Advanced", isExpanded: $advancedExpanded) {
                LabeledContent("Prompt strength") {
                    HStack {
                        Slider(value: $viewModel.request.guidance, in: 1...15, step: 0.5).labelsHidden()
                            .accessibilityLabel("Prompt strength").accessibilityValue(String(format: "%.1f", viewModel.request.guidance))
                        Text(String(format: "%.1f", viewModel.request.guidance)).monospacedDigit().frame(width: 32, alignment: .trailing)
                    }
                }
                Text("Higher values follow the description more closely, with less variety.").font(.caption).foregroundStyle(.secondary)
                if viewModel.request.usesSteps {
                    LabeledContent("Steps") {
                        HStack {
                            Slider(value: Binding(get: { Double(viewModel.request.steps) }, set: { viewModel.request.steps = Int($0) }),
                                   in: 10...200, step: 5).labelsHidden()
                                .accessibilityLabel("Steps").accessibilityValue("\(viewModel.request.steps)")
                            Text("\(viewModel.request.steps)").monospacedDigit().frame(width: 32, alignment: .trailing)
                        }
                    }
                }
                SeedRow(randomSeed: $viewModel.randomSeed, seedText: $viewModel.seedText, error: viewModel.seedError,
                        randomize: viewModel.randomizeSeed)
            }

            Section {
                if let reference = viewModel.request.referenceAudio {
                    WaveformPlayerView(url: reference, compact: true)
                    HStack {
                        Text(reference.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Replace\u{2026}") { showingImporter = true }.buttonStyle(.borderless)
                        Button("Remove") { viewModel.request.referenceAudio = nil }.buttonStyle(.borderless)
                    }
                } else {
                    Button("Choose Audio\u{2026}") { showingImporter = true }
                }
            } header: {
                Text("Reference audio")
            } footer: {
                Text("Optional. \(viewModel.referenceHelp)").foregroundStyle(.secondary)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                viewModel.setReferenceAudio(url)
                return true
            }

            if appState.settings.cloudEnabled {
                CloudTargetSection(model: viewModel.cloudRun, inputs: viewModel.cloudInputs, hosted: viewModel.hostedRequest)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onChange(of: viewModel.promptFocusRequest) { _, _ in promptFocused = true }
    }

    // MARK: Canvas

    @ViewBuilder
    private var canvas: some View {
        if !viewModel.engineReady && viewModel.cloudRun.target == .local {
            ScrollView { EngineSetupView(engine: .diffusers).padding(StudioTokens.Space.xl) }
        } else {
            VStack(spacing: 0) {
                if let canceled = appState.generationQueue.lastFinished(.audio), canceled.state == .cancelled,
                   appState.generationQueue.current(.audio) == nil {
                    CanceledNotice { appState.generationQueue.clearFinished() }
                    Divider()
                }
                main.frame(maxWidth: .infinity, maxHeight: .infinity).padding(StudioTokens.Space.l)
                PendingJobsList()
                if !viewModel.recentRecords.isEmpty {
                    Divider()
                    recent
                }
            }
        }
    }

    @ViewBuilder
    private var main: some View {
        let queue = appState.generationQueue
        if let job = queue.current(.audio) {
            VStack(spacing: StudioTokens.Space.m) {
                Text(job.payload.prompt).font(.title3).lineLimit(3).multilineTextAlignment(.center).foregroundStyle(.secondary)
                JobProgressBar(job: job) { viewModel.cancelCurrent() }
                    .frame(maxWidth: 520)
            }
        } else if let failed = queue.lastFinished(.audio), case .failed = failed.state, viewModel.selectedRecordID == nil {
            GenerationFailureView(job: failed)
        } else if let record = viewModel.displayedRecord {
            VStack(alignment: .leading, spacing: StudioTokens.Space.m) {
                Text(record.prompt).font(.title3).textSelection(.enabled).lineLimit(3)
                ForEach(record.files, id: \.self) { file in
                    WaveformPlayerView(url: file)
                }
                HStack(spacing: StudioTokens.Space.m) {
                    Text("\(record.modelName) \u{00B7} seed \(String(record.seed)) \u{00B7} made in \(String(format: "%.0f", record.seconds)) s \u{00B7} peak \(ByteFormatting.string(UInt64(max(0, record.peakMemoryBytes))))")
                        .monospacedDigit().foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Reuse Settings") {
                        appState.pendingAudioReuse = record.audioRequest.map { (record.modelID, $0, record.id) }
                        viewModel.consumePendingReuse()
                    }
                    .buttonStyle(.borderless)
                }
                .font(.callout)
            }
            .frame(maxWidth: 760)
        } else if viewModel.availableModels.isEmpty {
            StudioEmptyState(symbol: "waveform", title: "Create your first sound",
                             message: "Install an audio model to begin. MusicGen Small is quick and fits most Macs.") {
                Button("Browse Models") { navigate(.discover) }.buttonStyle(.borderedProminent)
            }
        } else {
            StudioEmptyState(symbol: "waveform", title: "Create your first sound",
                             message: "Describe a mood, instruments or a sound effect, then choose Generate. Tracks play here and appear in the Gallery.") {
                Button("Write a Prompt") { viewModel.promptFocusRequest += 1 }
            }
        }
    }

    private var recent: some View {
        let records = viewModel.recentRecords
        return ResultStrip(records: records, selection: $viewModel.stripSelection, pendingDelete: $viewModel.pendingDelete) {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(records) { record in
                    let highlighted = viewModel.stripSelection.count > 1
                        ? viewModel.stripSelection.contains(record.id) : record.id == viewModel.displayedRecord?.id
                    Button { viewModel.clickRecord(record) } label: {
                        HStack(spacing: StudioTokens.Space.s) {
                            Image(systemName: viewModel.stripSelection.count > 1
                                  ? (highlighted ? "checkmark.circle.fill" : "circle")
                                  : (highlighted ? "play.circle.fill" : "waveform"))
                                .foregroundStyle(highlighted ? Color.accentColor : .secondary)
                                .frame(width: 20)
                                .accessibilityHidden(true)
                            Text(record.prompt).lineLimit(1)
                            Spacer()
                            if let request = record.audioRequest {
                                Text("\(Int(request.durationSeconds)) s \u{00B7} \(request.format.title)")
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                            Text(record.createdAt.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary).font(.caption)
                        }
                        .padding(.horizontal, StudioTokens.Space.m).padding(.vertical, 6)
                        .background(highlighted ? Color.accentColor.opacity(0.12) : .clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        GalleryActions(records: ResultStrip<EmptyView>.targets(for: record, selection: viewModel.stripSelection, in: records)) {
                            viewModel.pendingDelete = $0
                        }
                    }
                    .accessibilityAddTraits(highlighted ? .isSelected : [])
                }
            }
        }
        .frame(height: 150)
        }
    }
}
