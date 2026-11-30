import AppKit
import SwiftUI

/// Inspector for one model: pick a version, change generation settings, and
/// watch the memory estimate and badge update live.
struct ModelDetailView: View {
    let model: ModelDescriptor
    let state: DiscoverViewModel.ReportState?
    let budget: MemoryBudget
    let trainingEnabled: Bool
    var onRetry: () -> Void = {}
    var onSelectVersion: (ModelVersionRef) -> Void = { _ in }

    @State private var variantIndex = 0
    @State private var settings = EstimateSettings()
    @State private var training = TrainingSettings()
    @State private var pendingDownload: DownloadRequest?
    @Environment(\.openURL) private var openURL
    @Environment(\.navigate) private var navigate
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            header
            switch state {
            case .loaded(let descriptor, let report)?:
                loadedSections(descriptor: descriptor, report: report)
            case .failed(let message)?:
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button("Try Again", action: onRetry)
                }
            case .loading?, nil:
                Section {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Reading model files\u{2026}").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: stateKey) { resetForLoadedState() }
        .sheet(item: $pendingDownload) { request in
            DownloadConfirmationSheet(request: request, estimate: downloadEstimate(for: request))
        }
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                if let author = model.author {
                    Text("by \(author)").foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if let task = model.task { Chip(text: task.title) }
                    if architecture != .unknown { Chip(text: architecture.title) }
                    if architecture.isHighMemory { Chip(text: "High memory", tint: .orange) }
                }
            }
            .padding(.vertical, 4)
            if let preview = model.previewImageURL {
                AsyncImage(url: preview) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(maxWidth: .infinity, minHeight: 180, maxHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            }
            if let url = model.webURL {
                if url.isFileURL {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(.link)
                } else {
                    Link(destination: url) {
                        Label(openLabel, systemImage: "arrow.up.right.square")
                    }
                }
            }
        }
        if let versions = model.versions, versions.count > 1 {
            Section("Model version") {
                Picker("Version", selection: Binding(get: { model.sourceID },
                                                     set: { id in if let ref = versions.first(where: { $0.id == id }) { onSelectVersion(ref) } })) {
                    ForEach(versions) { ref in
                        Text(ref.baseModel.map { "\(ref.name) (\($0))" } ?? ref.name).tag(ref.id)
                    }
                }
                .labelsHidden()
            }
        }
        if let words = model.triggerWords, !words.isEmpty {
            Section {
                Text(words.joined(separator: ", ")).textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(words.joined(separator: ", "), forType: .string)
                }
            } header: {
                Text("Trigger words")
            } footer: {
                Text("Include these in your prompt to activate this LoRA\u{2019}s style or subject.").foregroundStyle(.secondary)
            }
        }
        if model.gated != .open && model.source == .civitai {
            Section {
                Label("Early access on Civitai: only supporters of the creator can download this version for now.", systemImage: "lock.fill")
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if model.gated != .open {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Accept license on Hugging Face").font(.callout.weight(.medium))
                        Text(model.gated == .manual
                             ? "The author reviews access requests. After approval, add your Hugging Face token in Settings."
                             : "Access is granted right after you accept. Then add your Hugging Face token in Settings for exact estimates and downloads.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "lock.fill")
                }
                if let url = model.webURL {
                    Button("Open License Page") { openURL(url) }
                }
            }
        }
    }

    // MARK: Loaded

    @ViewBuilder
    private func loadedSections(descriptor: ModelDescriptor, report: WeightsReport) -> some View {
        let media = descriptor.task?.mediaKind ?? report.architecture.mediaKind
        if report.variants.isEmpty {
            Section {
                Label("No model weights found in this repository.", systemImage: "questionmark.folder")
                Text(report.sourceDescription).font(.caption).foregroundStyle(.secondary)
            }
        } else {
            let index = min(variantIndex, report.variants.count - 1)
            let variant = report.variants[index]
            let estimate = MemoryEstimator.estimate(variant: variant, architecture: report.architecture,
                                                    mediaKind: media, settings: settings)

            if report.variants.count > 1 {
                Section(descriptor.source == .huggingFace ? "Version" : "File") {
                    Picker("Version", selection: $variantIndex) {
                        ForEach(report.variants.indices, id: \.self) { i in
                            let option = MemoryEstimator.estimate(variant: report.variants[i], architecture: report.architecture,
                                                                  mediaKind: media, settings: settings)
                            Text("\(report.variants[i].label) \u{2014} \(ByteFormatting.estimate(option.recommendedBytes)) \u{00B7} \(budget.tier(for: option).title)")
                                .tag(i)
                        }
                    }
                    .labelsHidden()
                }
            }

            if report.isLoRA {
                Section("LoRA") {
                    Label("A LoRA adds a style or subject to a base model; it can\u{2019}t generate on its own.", systemImage: "puzzlepiece.extension")
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent("Base model", value: report.architecture == .unknown ? "Unknown" : report.architecture.title)
                    LabeledContent("Adds to memory", value: ByteFormatting.estimate(variant.storedWeightBytes))
                }
            } else {
            Section("Memory") {
                MemoryBreakdownView(
                    estimate: estimate, budget: budget,
                    suggestion: MemoryAdvice.suggestion(report: report, currentVariant: index, mediaKind: media,
                                                        settings: settings, budget: budget)
                )
                .padding(.vertical, 4)
                if appState.settings.cloudEnabled, budget.tier(for: estimate) != .comfortable, let media {
                    Label(cloudAdvice(architecture: report.architecture, media: media), systemImage: "cloud")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                settingsControls(media: media, quantized: variant.isQuantized)
            } header: {
                Text("Generation settings")
            } footer: {
                Text("The estimate updates as you change these.").foregroundStyle(.secondary)
            }
            }

            Section("Download") {
                LabeledContent("Size", value: ByteFormatting.string(variant.diskBytes))
                LabeledContent("Files", value: "\(variant.files.count)")
                LabeledContent("Stored as", value: variant.precisionLabel)
                ForEach(variant.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if variant.format.canExecuteCode {
                    Label("Pickle files (.ckpt, .bin, .pt) can run code on your Mac when loaded. Only use them from sources you trust.",
                          systemImage: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warning = runWarning(descriptor: descriptor, variant: variant, architecture: report.architecture, media: media) {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                downloadControls(descriptor: descriptor, variant: variant, architecture: report.architecture)
            }

            Section("Components") {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    GridRow {
                        Text("Part"); Text("Params"); Text("Stored"); Text("Type")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    ForEach(variant.components, id: \.self) { component in
                        GridRow {
                            Text(component.name).lineLimit(1)
                            Text(MemoryEstimator.formatParameters(component.parameterCount)).monospacedDigit()
                            Text(ByteFormatting.string(component.storedBytes)).monospacedDigit()
                            Text(component.confidence == .community ? "typical" : component.precisionLabel)
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                }
                Text(report.sourceDescription).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if trainingEnabled && report.architecture.isTrainable {
                trainingSection(variant: variant, architecture: report.architecture)
            }

            Section("About") {
                if let license = descriptor.license {
                    LabeledContent("License") {
                        if let url = license.url {
                            Link(license.displayName, destination: url)
                        } else {
                            Text(license.displayName)
                        }
                    }
                }
                LabeledContent("Runs with", value: descriptor.compatibleBackends.map(\.title).joined(separator: ", ").nilIfEmpty ?? "Unknown")
                LabeledContent("LoRA training", value: report.architecture.isTrainable ? "Supported" : "Not supported")
                if let revision = descriptor.revision {
                    LabeledContent("Revision", value: String(revision.prefix(10))).textSelection(.enabled)
                }
            }
        }
    }

    private var openLabel: String {
        switch model.source {
        case .huggingFace: return "Open on Hugging Face"
        case .civitai: return "Open on Civitai"
        case .url, .local: return "Open Link"
        }
    }

    /// Explains up front when ModelForge can download a model but not run it yet.
    private func runWarning(descriptor: ModelDescriptor, variant: WeightsVariant, architecture: ModelArchitecture, media: MediaKind?) -> String? {
        guard media == .image, !variant.isLoRA, variant.id != "pipeline" else { return nil }
        let weights = variant.files.filter { WeightsLayoutResolver.isWeightFile($0.path) }
        guard weights.count == 1 else { return nil }
        if SingleFileConfigs.family(for: architecture) == nil {
            return "ModelForge can download this file, but it runs single-file checkpoints only for SD 1.5 and SDXL so far. For \(architecture == .unknown ? "this model" : architecture.title), use a full pipeline (diffusers) version."
        }
        if weights[0].format == .gguf {
            return "GGUF image checkpoints need the MLX engine, which isn\u{2019}t available yet."
        }
        return nil
    }

    // MARK: Download

    @ViewBuilder
    private func downloadControls(descriptor: ModelDescriptor, variant: WeightsVariant, architecture: ModelArchitecture) -> some View {
        let installedID = InstalledModelID.make(descriptorID: descriptor.id, variantID: variant.id)
        if let job = appState.downloads.job(forInstalledID: installedID) {
            DownloadRowView(job: job)
        } else if let installed = appState.library.model(id: installedID) {
            HStack {
                Label("In your Library", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([installed.folderURL]) }
                Button("Open Library") { navigate(.library) }
            }
        } else {
            Button {
                pendingDownload = DownloadRequest.make(descriptor: descriptor, variant: variant, architecture: architecture,
                                                       storage: appState.settings.storageDirectory)
            } label: {
                Label("Download\u{2026}", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func downloadEstimate(for request: DownloadRequest) -> MemoryEstimate {
        let media = request.descriptor.task?.mediaKind ?? request.architecture.mediaKind
        return MemoryEstimator.estimate(variant: request.variant, architecture: request.architecture,
                                        mediaKind: media, settings: settings)
    }

    // MARK: Settings controls

    @ViewBuilder
    private func settingsControls(media: MediaKind?, quantized: Bool) -> some View {
        switch media ?? .image {
        case .image:
            Picker("Size", selection: resolutionBinding) {
                ForEach(Self.imageSizes, id: \.self) { size in
                    Text("\(size.width) \u{00D7} \(size.height)").tag(size)
                }
            }
            Stepper("Batch size: \(settings.batchSize)", value: $settings.batchSize, in: 1...8)
        case .video:
            Picker("Size", selection: resolutionBinding) {
                ForEach(Self.videoSizes, id: \.self) { size in
                    Text("\(size.width) \u{00D7} \(size.height)").tag(size)
                }
            }
            Stepper("Frames: \(settings.frames)", value: $settings.frames, in: 9...257, step: 8)
        case .audio:
            LabeledContent("Duration") {
                HStack {
                    Slider(value: $settings.durationSeconds, in: 5...240, step: 5) { Text("Duration") }
                        .labelsHidden()
                    Text("\(Int(settings.durationSeconds)) s").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
            }
        }
        Picker("Load precision", selection: $settings.precision) {
            ForEach(PrecisionChoice.allCases) { Text($0.title).tag($0) }
        }
        .disabled(quantized)
        .help(quantized ? "This version is already quantized and loads at its stored size." : "Lower precision uses less memory with some quality loss.")
    }

    /// "Run in Cloud" for models that don't fit (spec §3.1): where it can run; the price is shown before confirming.
    private func cloudAdvice(architecture: ModelArchitecture, media: MediaKind) -> String {
        let hosted = Set(HostedCatalog.models.filter { $0.media == media && $0.families.contains(architecture) }.map(\.provider.title)).sorted()
        let places = hosted + ["a rented GPU on RunPod"]
        return "Or run it in the cloud: \(ListFormatter.localizedString(byJoining: places)). Choose Run On \u{2192} Cloud in the workspace; the cost is shown before anything starts."
    }

    // MARK: Training

    @ViewBuilder
    private func trainingSection(variant: WeightsVariant, architecture: ModelArchitecture) -> some View {
        let estimate = MemoryEstimator.estimateTraining(variant: variant, architecture: architecture, settings: training)
        Section {
            Picker("LoRA rank", selection: $training.loraRank) {
                ForEach([4, 8, 16, 32, 64, 128], id: \.self) { Text("\($0)").tag($0) }
            }
            Stepper("Batch size: \(training.batchSize)", value: $training.batchSize, in: 1...8)
            Picker("Resolution", selection: $training.resolution) {
                ForEach([512, 768, 1024], id: \.self) { Text("\($0) px").tag($0) }
            }
            Toggle("Gradient checkpointing", isOn: $training.gradientCheckpointing)
            Picker("Base model precision", selection: $training.basePrecision) {
                ForEach([PrecisionChoice.full, .half, .int8, .fourBit]) { Text($0.title).tag($0) }
            }
            Picker("Optimizer", selection: $training.optimizer) {
                ForEach(TrainingOptimizer.allCases) { Text($0.title).tag($0) }
            }
            if training.basePrecision == .int8 || training.basePrecision == .fourBit || !training.optimizer.runsOnMac {
                Text("8-bit and 4-bit base models and 8-bit AdamW need training tools that don\u{2019}t run on Apple GPUs yet. On this Mac, ModelForge trains with a 16- or 32-bit base model and AdamW or SGD.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(estimate.lines, id: \.self) { line in
                    GridRow {
                        Text(line.label).foregroundStyle(.secondary)
                        Text(ByteFormatting.string(line.bytes)).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                    .font(.caption)
                }
            }
            HStack {
                Text("Total").font(.callout.weight(.semibold))
                Spacer()
                Text(ByteFormatting.estimate(estimate.totalBytes)).monospacedDigit().font(.callout.weight(.semibold))
                CompatibilityBadge(tier: budget.tier(forRequiredBytes: estimate.totalBytes))
            }
            Text("\(MemoryEstimator.formatParameters(estimate.trainableParameters)) trainable parameters \u{00B7} \(estimate.confidence.title)")
                .font(.caption).foregroundStyle(.secondary)
        } header: {
            Text("LoRA training estimate")
        }
    }

    // MARK: State

    private var architecture: ModelArchitecture {
        if case .loaded(_, let report)? = state { return report.architecture }
        return model.architecture
    }

    private var stateKey: String {
        switch state {
        case .loaded(let descriptor, _)?: return "loaded-\(descriptor.id)"
        case .failed?: return "failed-\(model.id)"
        default: return "loading-\(model.id)"
        }
    }

    private func resetForLoadedState() {
        guard case .loaded(let descriptor, let report)? = state else { return }
        let media = descriptor.task?.mediaKind ?? report.architecture.mediaKind
        settings = .defaults(for: report.architecture, mediaKind: media, modelName: descriptor.name)
        variantIndex = MemoryEstimator.preferredVariantIndex(
            variants: report.variants, architecture: report.architecture, mediaKind: media, budget: budget,
            modelName: descriptor.name
        ) ?? 0
        training = TrainingSettings()
        training.resolution = report.architecture == .sd15 ? 512 : 1024
    }

    struct Size: Hashable {
        var width: Int
        var height: Int
    }

    static let imageSizes = [
        Size(width: 512, height: 512), Size(width: 768, height: 768), Size(width: 1024, height: 1024),
        Size(width: 832, height: 1216), Size(width: 1216, height: 832), Size(width: 1536, height: 1536),
        Size(width: 2048, height: 2048),
    ]

    static let videoSizes = [
        Size(width: 512, height: 320), Size(width: 704, height: 480), Size(width: 720, height: 480),
        Size(width: 768, height: 512), Size(width: 832, height: 480), Size(width: 848, height: 480),
        Size(width: 1280, height: 720),
    ]

    private var resolutionBinding: Binding<Size> {
        Binding(
            get: { Size(width: settings.width, height: settings.height) },
            set: { settings.width = $0.width; settings.height = $0.height }
        )
    }
}

/// Small capsule label.
struct Chip: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint == .secondary ? Color.primary : tint)
    }
}

extension String {
    nonisolated var nilIfEmpty: String? { isEmpty ? nil : self }
}
