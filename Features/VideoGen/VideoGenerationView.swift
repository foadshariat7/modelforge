import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Video workspace: the player in the center, controls in the inspector on the right and
/// Generate pinned below them. Time is a first-class setting: length, frames and fps show together.
struct VideoGenerationView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let viewModel = appState.videoWorkspace()
        VideoWorkspace(viewModel: viewModel)
            .navigationTitle("Video")
            .onAppear { viewModel.consumePendingReuse() }
    }
}

private struct VideoWorkspace: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: VideoGenerationViewModel
    @State private var showingImporter = false
    @State private var showingVideoImporter = false
    @FocusState private var promptFocused: Bool
    @AppStorage("video.advancedExpanded") private var advancedExpanded = false

    var body: some View {
        let queue = appState.generationQueue
        WorkspaceShell {
            canvas
        } inspector: {
            settings
        } footer: {
            GenerationActionBar(summary: viewModel.runSummary, blocker: viewModel.generateBlocker,
                                queueBusy: queue.current != nil, canCancel: queue.current(.video) != nil,
                                generate: { viewModel.generate() }, cancel: { viewModel.cancelCurrent() })
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let record = viewModel.displayedRecord, queue.current(.video) == nil {
                    Button { NSWorkspace.shared.activateFileViewerSelecting(record.files) } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    .help("Show the video file in Finder")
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
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                viewModel.setStartImage(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
    }

    // MARK: Inspector

    private var settings: some View {
        Form {
            Section("Model") {
                if viewModel.availableModels.isEmpty {
                    Text("No video models installed yet. LTX-Video is fast and a good first choice; Wan 2.1 1.3B gives smoother motion.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Browse Models") { navigate(.discover) }
                } else {
                    Picker("Model", selection: $viewModel.selectedModelID) {
                        ForEach(viewModel.availableModels) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    ModelFacts(support: viewModel.support, estimate: viewModel.estimate, budget: appState.memoryBudget,
                               suggestion: viewModel.memorySuggestion, tier: viewModel.tier)
                }
            }

            // Image-to-video: the start image sits right under the model, since some models require it.
            if viewModel.startImageSupport.supported || viewModel.request.startImage != nil {
                Section {
                    if let url = viewModel.request.startImage {
                        HStack(alignment: .top) {
                            ThumbnailView(url: url, maxPixels: 160)
                                .frame(width: 96, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                HStack {
                                    Button("Replace\u{2026}") { showingImporter = true }
                                    Button("Remove") { viewModel.clearStartImage() }
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        if !viewModel.startImageSupport.supported {
                            StatusNotice(text: "This model can\u{2019}t start from an image. Remove it, or choose a model that can.", tone: .caution)
                                .font(.caption)
                        }
                    } else {
                        Button("Choose Start Image\u{2026}") { showingImporter = true }
                    }
                } header: {
                    Text("Start image")
                } footer: {
                    Text(viewModel.startImageSupport.required
                         ? "Required. The video starts from this picture."
                         : "Optional. Animate a picture: the video starts from it, and the size switches to match its shape.")
                        .foregroundStyle(.secondary)
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first else { return false }
                    viewModel.setStartImage(url)
                    return true
                }
            }

            Section("Scene") {
                PromptEditor(label: "Scene description",
                             placeholder: "The scene, the motion and the camera, e.g. a red fox trotting through fresh snow at dawn, slow tracking shot",
                             text: $viewModel.request.prompt, focus: $promptFocused)
                DisclosureGroup("Avoid") {
                    TextField("What to avoid", text: $viewModel.request.negativePrompt, axis: .vertical).lineLimit(1...3)
                }
            }

            Section("Length") {
                LabeledContent("Length") {
                    Slider(value: Binding(get: { Double(viewModel.request.frames) },
                                          set: { viewModel.request.frames = viewModel.rules.validFrames(Int($0)) }),
                           in: Double(viewModel.rules.minFrames)...Double(viewModel.rules.maxFrames),
                           step: Double(viewModel.rules.frameMultiple))
                        .labelsHidden()
                        .accessibilityLabel("Length").accessibilityValue(viewModel.lengthDescription)
                }
                Text(viewModel.lengthDescription).font(.callout).monospacedDigit()
                Text("This model makes frames in steps of \(viewModel.rules.frameMultiple). Longer clips take more time and memory.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Output") {
                LabeledContent("Size") {
                    HStack(spacing: 4) {
                        TextField("Width", value: $viewModel.request.width, format: .number.grouping(.never))
                            .labelsHidden().frame(width: 56).multilineTextAlignment(.trailing).monospacedDigit()
                        Text("\u{00D7}").foregroundStyle(.secondary)
                        TextField("Height", value: $viewModel.request.height, format: .number.grouping(.never))
                            .labelsHidden().frame(width: 56).multilineTextAlignment(.trailing).monospacedDigit()
                        Menu {
                            ForEach(viewModel.rules.sizePresets, id: \.self) { preset in
                                Button("\(preset.label)  \(preset.width) \u{00D7} \(preset.height)") { viewModel.applyPreset(preset) }
                            }
                        } label: {
                            Image(systemName: "aspectratio")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Size presets")
                        .accessibilityLabel("Size presets")
                    }
                }
                .onChange(of: viewModel.request.width) { _, value in viewModel.request.width = viewModel.rules.validSize(value) }
                .onChange(of: viewModel.request.height) { _, value in viewModel.request.height = viewModel.rules.validSize(value) }
                Stepper("Clips per run: \(viewModel.request.count)", value: $viewModel.request.count, in: 1...4)
                Picker("Format", selection: $viewModel.request.codec) {
                    ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
                }
            }

            Section("Advanced", isExpanded: $advancedExpanded) {
                LabeledContent("Steps") {
                    HStack {
                        Slider(value: Binding(get: { Double(viewModel.request.steps) }, set: { viewModel.request.steps = Int($0) }),
                               in: 4...80, step: 1).labelsHidden()
                            .accessibilityLabel("Steps").accessibilityValue("\(viewModel.request.steps)")
                        Text("\(viewModel.request.steps)").monospacedDigit().frame(width: 28, alignment: .trailing)
                    }
                }
                Text("Each step takes about the same time; fewer steps finish sooner with less detail.").font(.caption).foregroundStyle(.secondary)
                LabeledContent("Guidance") {
                    HStack {
                        Slider(value: $viewModel.request.guidance, in: 1...12, step: 0.5).labelsHidden()
                            .accessibilityLabel("Guidance").accessibilityValue(String(format: "%.1f", viewModel.request.guidance))
                        Text(String(format: "%.1f", viewModel.request.guidance)).monospacedDigit().frame(width: 32, alignment: .trailing)
                    }
                }
                if viewModel.request.guidance2 != nil {
                    LabeledContent("Low-noise guidance") {
                        HStack {
                            Slider(value: Binding(get: { viewModel.request.guidance2 ?? 3 }, set: { viewModel.request.guidance2 = $0 }),
                                   in: 1...12, step: 0.5).labelsHidden()
                                .accessibilityLabel("Low-noise guidance")
                            Text(String(format: "%.1f", viewModel.request.guidance2 ?? 3)).monospacedDigit().frame(width: 32, alignment: .trailing)
                        }
                    }
                    Text("Wan 2.2 A14B works in two stages: the first expert sets the layout and motion, the second adds detail. This is the second one\u{2019}s guidance.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                SeedRow(randomSeed: $viewModel.randomSeed, seedText: $viewModel.seedText, error: viewModel.seedError,
                        randomize: viewModel.randomizeSeed)
            }

            if viewModel.rules.supportsVideoToVideo || viewModel.request.sourceVideo != nil {
                sourceVideoSection
            }
            if viewModel.rules.supportsLoRA || !(viewModel.request.loras ?? []).isEmpty {
                loraSection
            }

            if appState.settings.cloudEnabled {
                CloudTargetSection(model: viewModel.cloudRun, inputs: viewModel.cloudInputs, hosted: viewModel.hostedRequest)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onChange(of: viewModel.promptFocusRequest) { _, _ in promptFocused = true }
    }

    // MARK: Video to video and LoRAs (Phase 6)

    private var sourceVideoSection: some View {
        Section {
            if let url = viewModel.request.sourceVideo {
                HStack(alignment: .top) {
                    ThumbnailView(url: url, maxPixels: 160)
                        .frame(width: 96, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if let info = viewModel.sourceInfo {
                            Text("\(info.width) \u{00D7} \(info.height) \u{00B7} \(String(format: "%.1f", info.seconds)) s")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        HStack {
                            Button("Replace\u{2026}") { showingVideoImporter = true }
                            Button("Remove") { viewModel.clearSourceVideo() }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                LabeledContent("Change") {
                    HStack {
                        Slider(value: Binding(get: { viewModel.request.strength ?? 0.7 }, set: { viewModel.request.strength = $0 }),
                               in: 0.1...1, step: 0.05).labelsHidden().accessibilityLabel("How much to change the video")
                        Text("\(Int((viewModel.request.strength ?? 0.7) * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                if !viewModel.rules.supportsVideoToVideo {
                    StatusNotice(text: "This model can\u{2019}t restyle a video. Remove it, or choose a model that can.", tone: .caution).font(.caption)
                }
            } else {
                Button("Choose Source Video\u{2026}") { showingVideoImporter = true }
            }
        } header: {
            Text(viewModel.request.sourceVideo == nil ? "Source video" : "Source video (1)")
        } footer: {
            Text("Optional. Restyle a clip: the description says what it should become. Lower values keep more of the original.")
                .foregroundStyle(.secondary)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, ThumbnailCache.isVideo(url) else { return false }
            viewModel.setSourceVideo(url)
            return true
        }
        .fileImporter(isPresented: $showingVideoImporter, allowedContentTypes: [.movie]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                viewModel.setSourceVideo(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
    }

    private var loraSection: some View {
        Section {
            ForEach(Binding(get: { viewModel.request.loras ?? [] }, set: { viewModel.request.loras = $0.isEmpty ? nil : $0 })) { $lora in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(lora.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { viewModel.removeLoRA(lora.id) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove \(lora.name)").help("Remove")
                    }
                    HStack {
                        Slider(value: $lora.weight, in: -1...2, step: 0.05).labelsHidden().accessibilityLabel("\(lora.name) weight")
                        Text(String(format: "%.2f", lora.weight)).monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
            }
            Menu("Add LoRA") {
                if viewModel.compatibleLoRAs.isEmpty { Text("No LoRAs for this model family are installed") }
                ForEach(viewModel.compatibleLoRAs) { lora in Button(lora.name) { viewModel.addLoRA(lora) } }
                Divider()
                Button("Find LoRAs in Discover\u{2026}") { navigate(.discover) }
            }
        } header: {
            Text((viewModel.request.loras ?? []).isEmpty ? "LoRAs" : "LoRAs (\(viewModel.request.loras!.count))")
        } footer: {
            Text("Style or motion add-ons made for this model family.").foregroundStyle(.secondary)
        }
    }

    // MARK: Canvas

    @ViewBuilder
    private var canvas: some View {
        if !viewModel.engineReady && viewModel.cloudRun.target == .local {
            ScrollView { EngineSetupView(engine: .diffusers).padding(StudioTokens.Space.xl) }
        } else {
            VStack(spacing: 0) {
                if let canceled = appState.generationQueue.lastFinished(.video), canceled.state == .cancelled,
                   appState.generationQueue.current(.video) == nil {
                    CanceledNotice { appState.generationQueue.clearFinished() }
                    Divider()
                }
                main.frame(maxWidth: .infinity, maxHeight: .infinity).padding(StudioTokens.Space.m)
                if let record = viewModel.displayedRecord, appState.generationQueue.current(.video) == nil {
                    resultDetails(record)
                }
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
        if let job = queue.current(.video) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: StudioTokens.tileRadius).fill(.quaternary)
                    .overlay {
                        // The first frame so far, decoded every few steps (Phase 6), in the clip's shape.
                        if let preview = job.preview {
                            Image(nsImage: preview).resizable().interpolation(.medium).scaledToFill()
                                .clipShape(RoundedRectangle(cornerRadius: StudioTokens.tileRadius))
                                .accessibilityLabel("Preview of the first frame so far")
                        }
                    }
                    .aspectRatio(CGFloat(job.videoRequest?.width ?? 16) / CGFloat(max(job.videoRequest?.height ?? 9, 1)), contentMode: .fit)
                    .clipped()
                    .frame(maxWidth: 900, maxHeight: .infinity)
                JobProgressBar(job: job) { viewModel.cancelCurrent() }
                    .frame(maxWidth: 520)
                    .padding(StudioTokens.Space.s)
            }
        } else if let failed = queue.lastFinished(.video), case .failed = failed.state, viewModel.selectedRecordID == nil {
            GenerationFailureView(job: failed)
        } else if let record = viewModel.displayedRecord, let url = record.primaryFile {
            VStack(spacing: StudioTokens.Space.xs) {
                VideoPlayerView(url: url)
                    .aspectRatio(CGFloat(record.videoRequest?.width ?? 16) / CGFloat(max(record.videoRequest?.height ?? 9, 1)), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                    .contextMenu { GalleryActions(records: [record]) { viewModel.pendingDelete = $0 } }
                    .accessibilityLabel("Generated video: \(record.prompt)")
                if record.files.count > 1 {
                    HStack {
                        ForEach(Array(record.files.enumerated()), id: \.offset) { index, file in
                            Button("Clip \(index + 1)") { NSWorkspace.shared.open(file) }
                        }
                    }
                }
            }
        } else if viewModel.availableModels.isEmpty {
            StudioEmptyState(symbol: "film", title: "Create your first video",
                             message: "Install a video model to begin. Video needs much more memory and time than images, so start with a short clip.") {
                Button("Browse Models") { navigate(.discover) }.buttonStyle(.borderedProminent)
            }
        } else {
            StudioEmptyState(symbol: "film", title: "Create your first video",
                             message: "Describe the scene, its motion and the camera, then choose Generate. Start short, then lengthen what works.") {
                Button("Describe the Scene") { viewModel.promptFocusRequest += 1 }
            }
        }
    }

    private func resultDetails(_ record: GenerationRecord) -> some View {
        HStack(spacing: StudioTokens.Space.m) {
            Text(recordSummary(record)).monospacedDigit().lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Reuse Settings") {
                appState.pendingVideoReuse = record.videoRequest.map { (record.modelID, $0, record.id) }
                viewModel.consumePendingReuse()
            }
            .buttonStyle(.borderless)
            .help("Load this clip's model, description and settings into the inspector")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.xs)
    }

    private func recordSummary(_ record: GenerationRecord) -> String {
        var parts = [record.modelName]
        if let request = record.videoRequest {
            parts.append("\(request.width)\u{00D7}\(request.height)")
            parts.append(String(format: "%.1f s", request.durationSeconds))
        }
        parts.append("seed \(String(record.seed))")
        parts.append("made in \(Duration.seconds(record.seconds.rounded()).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))")
        parts.append("peak \(ByteFormatting.string(UInt64(max(0, record.peakMemoryBytes))))")
        return parts.joined(separator: " \u{00B7} ")
    }

    private var recent: some View {
        let records = viewModel.recentRecords
        return ResultStrip(records: records, selection: $viewModel.stripSelection, pendingDelete: $viewModel.pendingDelete) {
        ScrollView(.horizontal) {
            LazyHStack(spacing: StudioTokens.Space.xs) {
                ForEach(records) { record in
                    let highlighted = viewModel.stripSelection.count > 1
                        ? viewModel.stripSelection.contains(record.id) : record.id == viewModel.displayedRecord?.id
                    Button { viewModel.clickRecord(record) } label: {
                        ThumbnailView(url: record.primaryFile, maxPixels: 160)
                            .frame(width: 104, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                            .overlay(alignment: .bottomLeading) {
                                Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2).padding(5)
                            }
                            .overlay(RoundedRectangle(cornerRadius: StudioTokens.controlRadius)
                                .stroke(highlighted ? Color.accentColor : .clear, lineWidth: 2))
                            .overlay(alignment: .topTrailing) { SelectionCheck(isOn: viewModel.stripSelection.count > 1 && highlighted) }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        GalleryActions(records: ResultStrip<EmptyView>.targets(for: record, selection: viewModel.stripSelection, in: records)) {
                            viewModel.pendingDelete = $0
                        }
                    }
                    .help(record.prompt)
                    .accessibilityLabel(record.prompt)
                    .accessibilityAddTraits(highlighted ? .isSelected : [])
                }
            }
            .padding(.horizontal, StudioTokens.Space.s)
            .padding(.vertical, StudioTokens.Space.xs)
        }
        .frame(height: 80)
        }
    }
}
