import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Image workspace: the result in the center, generation controls in the inspector on the right,
/// and Generate always visible below them. The view model lives in AppState, so drafts survive navigation.
struct ImageGenerationView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let viewModel = appState.imageWorkspace()
        ImageWorkspace(viewModel: viewModel)
            .navigationTitle("Image")
            .onAppear { viewModel.consumePendingReuse() }
    }
}

private struct ImageWorkspace: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: ImageGenerationViewModel

    var body: some View {
        let queue = appState.generationQueue
        WorkspaceShell {
            ImageCanvas(viewModel: viewModel)
        } inspector: {
            ImageInspector(viewModel: viewModel)
        } footer: {
            GenerationActionBar(summary: viewModel.runSummary, blocker: viewModel.generateBlocker,
                                queueBusy: queue.current != nil, canCancel: queue.current(.image) != nil,
                                generate: { viewModel.generate() }, cancel: { viewModel.cancelCurrent() })
        }
        .toolbar { ImageToolbar(viewModel: viewModel) }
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
    }
}

// MARK: - Toolbar

private struct ImageToolbar: ToolbarContent {
    @Environment(\.navigate) private var navigate
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: ImageGenerationViewModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let record = viewModel.displayedRecord, appState.generationQueue.current(.image) == nil {
                Picker("Zoom", selection: $viewModel.actualSize) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").tag(false).help("Fit")
                    Image(systemName: "1.magnifyingglass").tag(true).help("Actual size")
                }
                .pickerStyle(.segmented)
                .help("Fit the result or show it at actual size")
                Button { NSWorkspace.shared.activateFileViewerSelecting(record.files) } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .help("Show the file in Finder")
            }
            Button { viewModel.openAsWorkflow(); navigate(.workflows) } label: {
                Label("Open as Workflow", systemImage: "point.3.connected.trianglepath.dotted")
            }
            .disabled(viewModel.selectedModel == nil)
            .help("Make a workflow from these settings, to change the picture step by step in Workflow Studio.")
            Button { Task { await appState.loadedModels.releaseAll() } } label: {
                Label("Release Loaded Models", systemImage: "memorychip")
            }
            .disabled(appState.generationQueue.current != nil)
            .help("Free the memory loaded models use. The next generation loads its model again. My Mac lists what\u{2019}s loaded.")
        }
    }
}

// MARK: - Inspector

/// A standalone VAE and textual-inversion embeddings (Phase 5).
private struct AddOnsSection: View {
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: ImageGenerationViewModel
    @Binding var expanded: Bool

    var body: some View {
        let embeddings = viewModel.request.embeddings ?? []
        Section(isExpanded: $expanded) {
            Picker("VAE", selection: Binding(get: { viewModel.request.vae?.id ?? "" }, set: { viewModel.setVAE($0.isEmpty ? nil : $0) })) {
                Text("Built-in").tag("")
                ForEach(viewModel.compatibleVAEs) { vae in Text(vae.name).tag(vae.id) }
                if let vae = viewModel.request.vae, !viewModel.compatibleVAEs.contains(where: { $0.id == vae.id }) {
                    Text(vae.name).tag(vae.id)
                }
            }
            Text(viewModel.compatibleVAEs.isEmpty ? "No standalone VAEs for this model family are installed. The model\u{2019}s own VAE is used."
                 : "Decodes the picture. Some VAEs give truer colors or finer detail than the built-in one.")
                .font(.caption).foregroundStyle(.secondary)

            ForEach(embeddings) { embedding in
                HStack {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(embedding.name).lineLimit(1).truncationMode(.middle)
                        Text("Word: \(embedding.token)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button { viewModel.removeEmbedding(embedding.id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("Remove \(embedding.name)").help("Remove")
                }
            }
            Menu("Add Embedding") {
                if viewModel.compatibleEmbeddings.isEmpty {
                    Text("No embeddings for this model family are installed")
                }
                ForEach(viewModel.compatibleEmbeddings) { embedding in
                    Menu(embedding.name) {
                        Button("Add to Prompt") { viewModel.addEmbedding(embedding, negative: false) }
                        Button("Add to Avoid") { viewModel.addEmbedding(embedding, negative: true) }
                    }
                }
                Divider()
                Button("Find Embeddings in Discover\u{2026}") { navigate(.discover) }
            }
            Text("An embedding is brought in by its word in the prompt (or in what to avoid).").font(.caption).foregroundStyle(.secondary)
        } header: {
            let count = embeddings.count + (viewModel.request.vae == nil ? 0 : 1)
            Text(count == 0 ? "VAE and embeddings" : "VAE and embeddings (\(count))")
        }
    }
}

/// A ControlNet and the picture that guides it (Phase 5).
private struct GuideImageSection: View {
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: ImageGenerationViewModel
    @Binding var expanded: Bool
    @State private var showingImporter = false

    var body: some View {
        Section(isExpanded: $expanded) {
            Picker("ControlNet", selection: Binding(get: { viewModel.selectedControlNetID ?? "" },
                                                    set: { viewModel.setControlNet($0.isEmpty ? nil : $0) })) {
                Text("None").tag("")
                ForEach(viewModel.compatibleControlNets) { controlNet in Text(controlNet.name).tag(controlNet.id) }
            }
            if viewModel.compatibleControlNets.isEmpty {
                Text("No ControlNets for this model family are installed. A Canny ControlNet follows the outlines of a guide picture.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Find ControlNets in Discover\u{2026}") { navigate(.discover) }.buttonStyle(.link).font(.caption)
            }
            if let image = viewModel.request.control?.image ?? viewModel.guideImage {
                HStack(alignment: .top) {
                    ThumbnailView(url: image, maxPixels: 160)
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(image.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        HStack {
                            Button("Replace\u{2026}") { showingImporter = true }
                            Button("Remove") { viewModel.clearGuide() }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } else {
                Button("Choose Guide Image\u{2026}") { showingImporter = true }
            }
            if viewModel.request.control != nil {
                Toggle("Find edges first (Canny)", isOn: Binding(get: { viewModel.request.control?.detectEdges ?? true },
                                                                 set: { viewModel.request.control?.detectEdges = $0 }))
                Text("On for Canny ControlNets with an ordinary picture. Off when the guide image is already an edge map.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Strength") {
                    HStack {
                        Slider(value: Binding(get: { viewModel.request.control?.strength ?? 1 }, set: { viewModel.request.control?.strength = $0 }),
                               in: 0...2, step: 0.05).labelsHidden().accessibilityLabel("ControlNet strength")
                        Text(String(format: "%.2f", viewModel.request.control?.strength ?? 1)).monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
            }
            if let problem = viewModel.guideProblem {
                StatusNotice(text: problem, tone: .caution)
            }
        } header: {
            Text(viewModel.request.control == nil ? "Guide image" : "Guide image (1)")
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                viewModel.setGuideImage(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            viewModel.setGuideImage(url)
            expanded = true
            return true
        }
    }
}

/// "Loaded · 6.8 GB" or "Loads when you generate", under the model picker (Phase 5).
private struct LoadedStatus: View {
    let row: LoadedModels.Row?

    var body: some View {
        if let row {
            Label("Loaded \u{00B7} \(ByteFormatting.string(row.object.bytes))", systemImage: "memorychip")
                .font(.caption).foregroundStyle(.secondary)
                .help("In memory now, so the next generation starts without loading.")
        } else {
            Label("Loads when you generate", systemImage: "memorychip")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }
}

private struct ImageInspector: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: ImageGenerationViewModel
    @State private var showingImporter = false
    @FocusState private var promptFocused: Bool
    @AppStorage("image.advancedExpanded") private var advancedExpanded = false
    @AppStorage("image.startImageExpanded") private var startImageExpanded = false
    @AppStorage("image.lorasExpanded") private var lorasExpanded = false
    @AppStorage("image.addOnsExpanded") private var addOnsExpanded = false
    @AppStorage("image.guideExpanded") private var guideExpanded = false

    var body: some View {
        Form {
            Section("Model") {
                if viewModel.availableModels.isEmpty {
                    Text("No image models installed yet.").foregroundStyle(.secondary)
                    Button("Browse Models") { navigate(.discover) }
                } else {
                    Picker("Model", selection: $viewModel.selectedModelID) {
                        ForEach(viewModel.availableModels) { model in
                            Text("\(model.name) (\(model.variant.label))").tag(Optional(model.id))
                        }
                    }
                    .labelsHidden()
                    ModelFacts(support: viewModel.support, estimate: viewModel.estimate, budget: appState.memoryBudget,
                               suggestion: viewModel.memorySuggestion, tier: viewModel.tier)
                    LoadedStatus(row: appState.loadedModels.row(forModel: viewModel.selectedModelID))
                        .task(id: appState.generationQueue.current == nil) { await appState.loadedModels.refresh() }
                }
            }

            Section("Prompt") {
                PromptEditor(label: "Prompt", placeholder: "Describe the image: subject, setting, style, lighting",
                             text: $viewModel.request.prompt, focus: $promptFocused)
                DisclosureGroup("Negative prompt") {
                    TextField("What to avoid", text: $viewModel.request.negativePrompt, axis: .vertical)
                        .lineLimit(1...3)
                        .disabled((viewModel.request.guidance ?? 0) <= 1)
                    if (viewModel.request.guidance ?? 0) <= 1 {
                        Text("Negative prompts need guidance above 1 (in Advanced).").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Output") {
                AspectPicker(viewModel: viewModel)
                Stepper("Images per run: \(viewModel.request.batchSize)", value: $viewModel.request.batchSize, in: 1...4)
            }

            Section("Advanced", isExpanded: $advancedExpanded) {
                LabeledContent("Steps") {
                    HStack {
                        Slider(value: intBinding(\.steps), in: 1...80, step: 1).labelsHidden()
                            .accessibilityLabel("Steps").accessibilityValue("\(viewModel.request.steps)")
                        Text("\(viewModel.request.steps)").monospacedDigit().frame(width: 28, alignment: .trailing)
                    }
                }
                Text("More steps add detail but take longer.").font(.caption).foregroundStyle(.secondary)
                LabeledContent("Guidance") {
                    HStack {
                        Slider(value: guidanceBinding, in: 0...15, step: 0.5).labelsHidden()
                            .accessibilityLabel("Guidance").accessibilityValue(String(format: "%.1f", viewModel.request.guidance ?? 0))
                        Text(String(format: "%.1f", viewModel.request.guidance ?? 0)).monospacedDigit().frame(width: 32, alignment: .trailing)
                    }
                }
                Text("Higher values follow the prompt more literally.").font(.caption).foregroundStyle(.secondary)
                Picker("Sampler", selection: $viewModel.request.scheduler) {
                    ForEach(viewModel.schedulers) { Text($0.title).tag($0) }
                }
                .disabled(viewModel.schedulers.count <= 1)
                SeedRow(randomSeed: $viewModel.randomSeed, seedText: $viewModel.seedText, error: viewModel.seedError,
                        randomize: viewModel.randomizeSeed)
            }

            Section(isExpanded: $startImageExpanded) {
                if let url = viewModel.request.initImage {
                    HStack(alignment: .top) {
                        ThumbnailView(url: url, maxPixels: 160)
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            HStack {
                                Button("Replace\u{2026}") { showingImporter = true }
                                Button("Remove") { viewModel.clearInitImage() }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    LabeledContent("Strength") {
                        HStack {
                            Slider(value: $viewModel.request.strength, in: 0.05...1, step: 0.05).labelsHidden()
                                .accessibilityLabel("Strength")
                            Text("\(Int(viewModel.request.strength * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                    }
                    Text("How much the result may differ from the start image: \(viewModel.request.strength < 0.4 ? "subtle" : viewModel.request.strength < 0.75 ? "moderate" : "strong") changes.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Choose Start Image\u{2026}") { showingImporter = true }
                    Text("Optional. Make a variation of an existing picture. You can also drop an image here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text(viewModel.request.initImage == nil ? "Start image" : "Start image (1)")
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                viewModel.setInitImage(url)
                startImageExpanded = true
                return true
            }

            Section(isExpanded: $lorasExpanded) {
                ForEach($viewModel.request.loras) { $lora in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(lora.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button { viewModel.removeLoRA(lora.id) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(lora.name)").help("Remove")
                        }
                        HStack {
                            Slider(value: $lora.weight, in: -1...2, step: 0.05).labelsHidden()
                                .accessibilityLabel("\(lora.name) weight").accessibilityValue(String(format: "%.2f", lora.weight))
                            Text(String(format: "%.2f", lora.weight)).monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                Menu("Add LoRA") {
                    if viewModel.compatibleLoRAs.isEmpty {
                        Text("No LoRAs for this model family are installed")
                    }
                    ForEach(viewModel.compatibleLoRAs) { lora in
                        Button(lora.name) { viewModel.addLoRA(lora) }
                    }
                    Divider()
                    Button("Find LoRAs in Discover\u{2026}") { navigate(.discover) }
                }
                Text("Style or subject add-ons made for this model family.").font(.caption).foregroundStyle(.secondary)
            } header: {
                Text(viewModel.request.loras.isEmpty ? "LoRAs" : "LoRAs (\(viewModel.request.loras.count))")
            }

            if viewModel.supportsAddOns {
                AddOnsSection(viewModel: viewModel, expanded: $addOnsExpanded)
            }
            if viewModel.supportsControlNet {
                GuideImageSection(viewModel: viewModel, expanded: $guideExpanded)
            }
            if let notice = viewModel.reuseNotice {
                StatusNotice(text: notice, tone: .caution)
            }

            if appState.settings.cloudEnabled {
                CloudTargetSection(model: viewModel.cloudRun, inputs: viewModel.cloudInputs, hosted: viewModel.hostedRequest)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onChange(of: viewModel.promptFocusRequest) { _, _ in promptFocused = true }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                viewModel.setInitImage(url)
                if access { url.stopAccessingSecurityScopedResource() }
            }
        }
    }

    private func intBinding(_ keyPath: WritableKeyPath<ImageGenerationRequest, Int>) -> Binding<Double> {
        Binding(get: { Double(viewModel.request[keyPath: keyPath]) }, set: { viewModel.request[keyPath: keyPath] = Int($0) })
    }

    private var guidanceBinding: Binding<Double> {
        Binding(get: { viewModel.request.guidance ?? 0 }, set: { viewModel.request.guidance = $0 })
    }
}

/// Square, Portrait or Landscape with the exact size shown; Custom exposes width and height.
/// Typed sizes are adjusted to valid values when committed (Return or leaving the field).
private struct AspectPicker: View {
    @Bindable var viewModel: ImageGenerationViewModel
    @State private var custom = false

    private enum Shape: String, CaseIterable, Identifiable {
        case square = "Square", portrait = "Portrait", landscape = "Landscape", custom = "Custom"
        var id: String { rawValue }
    }

    private var presets: [SizePreset] { SizePreset.presets(for: viewModel.selectedModel?.architecture ?? .unknown) }

    private func preset(_ shape: Shape) -> SizePreset? {
        switch shape {
        case .square: return presets.first { $0.label == "Square" }
        case .portrait: return presets.first { $0.label == "Portrait 3:4" }
        case .landscape: return presets.first { $0.label == "Landscape 4:3" }
        case .custom: return nil
        }
    }

    private var current: Shape {
        if custom { return .custom }
        for shape in [Shape.square, .portrait, .landscape] {
            if let preset = preset(shape), preset.width == viewModel.request.width, preset.height == viewModel.request.height { return shape }
        }
        return .custom
    }

    var body: some View {
        Picker("Shape", selection: Binding(get: { current }, set: { shape in
            custom = shape == .custom
            if let preset = preset(shape) {
                viewModel.request.width = preset.width
                viewModel.request.height = preset.height
            }
        })) {
            ForEach(Shape.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        if current == .custom {
            LabeledContent("Size") {
                HStack(spacing: 4) {
                    TextField("Width", value: $viewModel.request.width, format: .number.grouping(.never))
                        .labelsHidden().frame(width: 56).multilineTextAlignment(.trailing).monospacedDigit()
                    Text("\u{00D7}").foregroundStyle(.secondary)
                    TextField("Height", value: $viewModel.request.height, format: .number.grouping(.never))
                        .labelsHidden().frame(width: 56).multilineTextAlignment(.trailing).monospacedDigit()
                    Menu {
                        ForEach(presets, id: \.self) { preset in
                            Button("\(preset.label)  \(preset.width) \u{00D7} \(preset.height)") {
                                viewModel.request.width = preset.width
                                viewModel.request.height = preset.height
                            }
                        }
                    } label: {
                        Image(systemName: "aspectratio")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Other aspect ratios")
                    .accessibilityLabel("Other aspect ratios")
                }
            }
            .onChange(of: viewModel.request.width) { _, value in viewModel.request.width = SizePreset.clamp(value) }
            .onChange(of: viewModel.request.height) { _, value in viewModel.request.height = SizePreset.clamp(value) }
        } else {
            LabeledContent("Size", value: "\(viewModel.request.width) \u{00D7} \(viewModel.request.height)")
                .monospacedDigit()
        }
    }
}

/// Random toggle, the locked seed with its validation message, Copy, and a dice that picks once and locks.
struct SeedRow: View {
    @Binding var randomSeed: Bool
    @Binding var seedText: String
    let error: String?
    let randomize: () -> Void

    var body: some View {
        Toggle("Random seed each run", isOn: $randomSeed)
        if !randomSeed {
            LabeledContent("Seed") {
                HStack(spacing: 6) {
                    TextField("Seed", text: $seedText).labelsHidden().frame(width: 110).monospacedDigit()
                    Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(seedText, forType: .string) } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless).help("Copy seed").accessibilityLabel("Copy seed")
                    .disabled(seedText.isEmpty)
                }
            }
        }
        Button("Pick a Random Seed and Lock It", systemImage: "dice", action: randomize)
            .buttonStyle(.borderless)
        if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.red)
        }
        Text("The same seed and settings make the same picture.").font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - Canvas

private struct ImageCanvas: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @Bindable var viewModel: ImageGenerationViewModel

    var body: some View {
        if !viewModel.engineReady && viewModel.cloudRun.target == .local {
            ScrollView {
                EngineSetupView(engine: .diffusers).padding(StudioTokens.Space.xl)
            }
        } else {
            VStack(spacing: 0) {
                if let canceled = appState.generationQueue.lastFinished(.image), canceled.state == .cancelled,
                   appState.generationQueue.current(.image) == nil {
                    CanceledNotice { appState.generationQueue.clearFinished() }
                    Divider()
                }
                main
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(StudioTokens.Space.m)
                if let record = viewModel.displayedRecord, appState.generationQueue.current(.image) == nil {
                    resultDetails(record)
                }
                PendingJobsList()
                if !viewModel.recentRecords.isEmpty {
                    Divider()
                    history
                }
            }
        }
    }

    @ViewBuilder
    private var main: some View {
        let queue = appState.generationQueue
        if let job = queue.current(.image) {
            ZStack(alignment: .bottom) {
                Group {
                    if let preview = job.preview {
                        Image(nsImage: preview).resizable().interpolation(.high).scaledToFit()
                            .overlay(alignment: .topLeading) {
                                Text("Preview").font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(.regularMaterial, in: Capsule())
                                    .padding(StudioTokens.Space.xs)
                            }
                    } else if let record = viewModel.displayedRecord, let url = record.primaryFile {
                        ThumbnailView(url: url, maxPixels: 1600, contentMode: .fit).opacity(0.35)
                    } else {
                        RoundedRectangle(cornerRadius: StudioTokens.tileRadius).fill(.quaternary)
                            .aspectRatio(CGFloat(job.imageRequest?.width ?? 1) / CGFloat(max(job.imageRequest?.height ?? 1, 1)), contentMode: .fit)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                JobProgressBar(job: job) { viewModel.cancelCurrent() }
                    .frame(maxWidth: 520)
                    .padding(StudioTokens.Space.s)
            }
        } else if let failed = queue.lastFinished(.image), case .failed = failed.state, viewModel.selectedRecordID == nil {
            GenerationFailureView(job: failed)
        } else if let record = viewModel.displayedRecord, let url = record.primaryFile {
            if viewModel.actualSize {
                ScrollView([.horizontal, .vertical]) {
                    ThumbnailView(url: url, maxPixels: 4096, contentMode: .fit)
                        .frame(width: CGFloat(record.imageRequest?.width ?? 1024), height: CGFloat(record.imageRequest?.height ?? 1024))
                }
                .accessibilityLabel("Generated image at actual size: \(record.prompt)")
            } else {
                ThumbnailView(url: url, maxPixels: 1600, contentMode: .fit)
                    .contextMenu { GalleryActions(records: [record]) { viewModel.pendingDelete = $0 } }
                    .accessibilityLabel("Generated image: \(record.prompt)")
            }
        } else if viewModel.availableModels.isEmpty {
            StudioEmptyState(symbol: "photo.on.rectangle.angled", title: "Create your first image",
                             message: "Install an image model to begin. SDXL is a good first choice on most Macs.") {
                Button("Browse Models") { navigate(.discover) }.buttonStyle(.borderedProminent)
            }
        } else {
            StudioEmptyState(symbol: "photo.on.rectangle.angled", title: "Create your first image",
                             message: "Describe what you want in the prompt, then choose Generate. Results appear here and in the Gallery.") {
                Button("Write a Prompt") { viewModel.promptFocusRequest += 1 }
            }
        }
    }

    private func resultDetails(_ record: GenerationRecord) -> some View {
        HStack(spacing: StudioTokens.Space.m) {
            Text("\(record.modelName) \u{00B7} seed \(String(record.seed)) \u{00B7} \(String(format: "%.1f", record.seconds)) s \u{00B7} peak \(ByteFormatting.string(UInt64(max(0, record.peakMemoryBytes))))")
                .monospacedDigit().lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Reuse Settings") {
                appState.pendingImageReuse = record.imageRequest.map { (record.modelID, $0, record.id) }
                viewModel.consumePendingReuse()
            }
            .buttonStyle(.borderless)
            .help("Load this result's model, prompt and settings into the inspector")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.xs)
    }

    private var history: some View {
        let records = viewModel.recentRecords
        return ResultStrip(records: records, selection: $viewModel.stripSelection, pendingDelete: $viewModel.pendingDelete) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: StudioTokens.Space.xs) {
                    ForEach(records) { record in
                        let highlighted = viewModel.stripSelection.count > 1
                            ? viewModel.stripSelection.contains(record.id) : record.id == viewModel.displayedRecord?.id
                        Button { viewModel.clickRecord(record) } label: {
                            ThumbnailView(url: record.primaryFile, maxPixels: 160)
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: StudioTokens.controlRadius))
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

// MARK: - Size presets

nonisolated struct SizePreset: Hashable, Sendable {
    var label: String
    var width: Int
    var height: Int

    /// Aspect-ratio presets around the family's native resolution, in multiples of 64.
    static func presets(for architecture: ModelArchitecture) -> [SizePreset] {
        let base: Double
        switch architecture {
        case .sd15: base = 512
        case .sd2: base = 768
        default: base = 1024
        }
        let area = base * base
        let ratios: [(String, Double, Double)] = [("Square", 1, 1), ("Portrait 3:4", 3, 4), ("Landscape 4:3", 4, 3),
                                                  ("Portrait 2:3", 2, 3), ("Landscape 3:2", 3, 2),
                                                  ("Tall 9:16", 9, 16), ("Wide 16:9", 16, 9)]
        return ratios.map { label, w, h in
            let width = (area * w / h).squareRoot()
            return SizePreset(label: label, width: round64(width), height: round64(area / width))
        }
    }

    static func round64(_ value: Double) -> Int { max(64, Int((value / 64).rounded()) * 64) }

    /// Diffusion models need multiples of 8 (64 is safest); keeps typing from producing invalid sizes.
    static func clamp(_ value: Int) -> Int {
        let bounded = min(max(value, 128), 2048)
        return (bounded / 8) * 8
    }
}
