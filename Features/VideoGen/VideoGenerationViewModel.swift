import Foundation
import ImageIO
import Observation

/// State for the Video workspace. Jobs share the generation queue with images and music.
@Observable
final class VideoGenerationViewModel {
    var selectedModelID: String? {
        didSet { if selectedModelID != oldValue { modelChanged() } }
    }
    var request = VideoGenerationRequest(prompt: "", width: 768, height: 512, frames: 97, fps: 24, steps: 40, guidance: 3)
    var randomSeed = true
    var seedText = ""
    var selectedRecordID: UUID?
    /// Multi-selection in the recent-results strip, for bulk copy, export and delete.
    var stripSelection = ResultSelection()
    /// Results waiting for the Move to Trash confirmation.
    var pendingDelete: [GenerationRecord] = []

    /// A click in the strip: shows that result and updates the multi-selection (⌘ and ⇧ supported).
    func clickRecord(_ record: GenerationRecord) {
        stripSelection.click(record.id, modifier: ResultSelection.currentModifier, in: recentRecords.map(\.id))
        selectedRecordID = record.id
    }

    /// After a Move to Trash, stop showing what's gone.
    func recordsDeleted(_ ids: [UUID]) {
        if let shown = selectedRecordID, ids.contains(shown) { selectedRecordID = nil }
        stripSelection.keepOnly(recentRecords.map(\.id))
    }
    var memoryWarning: String?

    @ObservationIgnored private let appState: AppState

    /// "Run On: This Mac / Cloud" (Cloud module).
    let cloudRun: CloudRunModel

    init(appState: AppState) {
        self.appState = appState
        cloudRun = CloudRunModel(appState: appState)
        selectedModelID = availableModels.first { appState.imageBackend.support(for: $0) == .supported }?.id
            ?? availableModels.first?.id
        modelChanged()
        consumePendingReuse()
    }

    // MARK: Models

    var availableModels: [RunnableModel] {
        appState.library.models.compactMap(RunnableModel.init).filter { $0.mediaKind == .video && !$0.isLoRA }
    }

    var selectedModel: RunnableModel? { availableModels.first { $0.id == selectedModelID } }
    var support: BackendSupport? { selectedModel.map(appState.imageBackend.support(for:)) }
    var rules: VideoRules { VideoRules.forArchitecture(selectedModel?.architecture ?? .ltxVideo) }

    var startImageSupport: (supported: Bool, required: Bool) {
        selectedModel.map(PyTorchBackend.startImageSupport(for:)) ?? (false, false)
    }

    var lengthDescription: String {
        "\(request.frames) frames \u{00B7} \(String(format: "%.1f", request.durationSeconds)) s at \(Int(request.fps)) fps"
    }

    // MARK: Memory

    var estimate: MemoryEstimate? {
        guard let model = selectedModel else { return nil }
        return MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: .video,
                                        settings: request.estimateSettings(for: model.architecture))
    }

    var tier: CompatibilityTier? { estimate.map(appState.memoryBudget.tier(for:)) }

    var memorySuggestion: String? {
        guard let model = selectedModel else { return nil }
        return MemoryAdvice.suggestion(report: WeightsReport(architecture: model.architecture, variants: [model.variant], sourceDescription: ""),
                                       currentVariant: 0, mediaKind: .video,
                                       settings: request.estimateSettings(for: model.architecture), budget: appState.memoryBudget)
    }

    // MARK: Generating

    var engineReady: Bool { appState.runtime.status(of: .diffusers).isReady }

    /// Why Generate is disabled, when it isn't obvious from the form.
    var blockedReason: String? {
        if startImageSupport.required && request.startImage == nil { return "This model animates a picture: choose a start image." }
        if request.startImage != nil && !startImageSupport.supported { return "This model can\u{2019}t start from an image." }
        return nil
    }

    /// Shown under the seed field; blocks Generate until fixed.
    var seedError: String? { SeedInput.error(seedText, random: randomSeed) }

    var canGenerate: Bool {
        selectedModel != nil && seedError == nil && (engineReady || cloudRun.target == .cloud)
            && (support == .supported || cloudRun.target == .cloud) && blockedReason == nil
            && !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Why Generate is unavailable, in words shown next to the button; nil when ready.
    var generateBlocker: String? {
        if availableModels.isEmpty { return "Install a video model to start." }
        guard selectedModel != nil else { return "Choose a model." }
        let local = cloudRun.target != .cloud
        if local && !engineReady { return "Finish setting up the engine to generate on this Mac." }
        if local, case .unsupported? = support { return "This model can\u{2019}t run on this Mac. Choose another model." }
        if let blockedReason { return blockedReason }
        if request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Describe the video to generate." }
        if let seedError { return seedError }
        if estimate == nil { return "Checking how much memory this needs\u{2026}" }
        return canGenerate ? nil : "Not ready to generate yet."
    }

    /// What Generate will queue, e.g. "848 × 480 · 97 frames (4.0 s at 24 fps) · This Mac".
    var runSummary: String {
        let clips = request.count == 1 ? "" : " \u{00B7} \(request.count) clips"
        return "\(request.width) \u{00D7} \(request.height) \u{00B7} \(lengthDescription)\(clips) \u{00B7} \(cloudRun.targetSummary)"
    }

    var promptFocusRequest = 0

    func generate(confirmed: Bool = false) {
        guard canGenerate, let model = selectedModel, let estimate else { return }
        if cloudRun.target == .cloud {
            cloudRun.requestConfirmation(uploads: cloudUploads)
            return
        }
        if !confirmed, appState.memoryBudget.tier(for: estimate) == .insufficient {
            memoryWarning = FriendlyMessages.insufficientMemory(modelName: model.name, estimate: estimate, budget: appState.memoryBudget,
                                                                suggestion: memorySuggestion ?? "Try fewer frames or a smaller size.")
            return
        }
        var job = request.normalized(for: model.architecture)
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(.video(job), model: model, estimatedBytes: estimate.recommendedBytes)
        selectedRecordID = nil
    }

    // MARK: Cloud

    var cloudInputs: CloudRunInputs? {
        guard let model = selectedModel, let estimate else { return nil }
        return CloudRunInputs(modelID: model.id, media: .video, prompt: request.prompt, width: request.width, height: request.height,
                       count: request.count, steps: request.steps, frames: request.frames, durationSeconds: request.durationSeconds,
                       hasStartImage: request.startImage != nil, loraCount: 0, estimateBytes: estimate.recommendedBytes)
    }

    var hostedRequest: HostedRequest? {
        guard let model = selectedModel else { return nil }
        _ = model
        return HostedRequest(video: request.normalized(for: model.architecture))
    }

    private var cloudUploads: [String] {
        var list = ["Your prompt and settings"]
        if request.startImage != nil { list.append("Your start picture") }
        return list
    }

    /// After the user confirmed the cloud cost.
    func enqueueCloud(_ options: CloudRunOptions) {
        guard let model = selectedModel, let estimate else { return }
        var job = request.normalized(for: model.architecture)
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(.video(job), model: model, estimatedBytes: estimate.recommendedBytes, cloud: options)
        selectedRecordID = nil
    }

    func cancelCurrent() {
        if let current = appState.generationQueue.current(.video) { appState.generationQueue.cancel(current) }
    }

    func randomizeSeed() {
        seedText = String(UInt32.random(in: 0...UInt32.max))
        randomSeed = false
    }

    func applyPreset(_ preset: SizePreset) {
        request.width = preset.width
        request.height = preset.height
    }

    /// Copies the picture into ModelForge's inputs folder so reuse keeps working,
    /// and matches the video's orientation to it.
    func setStartImage(_ url: URL) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Inputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension.isEmpty ? "png" : url.pathExtension)")
        request.startImage = (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : url
        if let size = Self.pixelSize(of: url) { matchAspect(width: size.width, height: size.height) }
    }

    func clearStartImage() { request.startImage = nil }

    /// Picks the size preset closest to the picture's aspect ratio.
    func matchAspect(width: Double, height: Double) {
        guard width > 0, height > 0 else { return }
        let target = width / height
        if let best = rules.sizePresets.min(by: {
            abs(log(Double($0.width) / Double($0.height) / target)) < abs(log(Double($1.width) / Double($1.height) / target))
        }) {
            applyPreset(best)
        }
    }

    static func pixelSize(of url: URL) -> (width: Double, height: Double)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    /// Applies settings from the Gallery ("Reuse Settings" or "Animate in Video").
    func consumePendingReuse() {
        if let image = appState.pendingVideoStartImage {
            appState.pendingVideoStartImage = nil
            if startImageSupport.supported == false,
               let capable = availableModels.first(where: { PyTorchBackend.startImageSupport(for: $0).supported }) {
                selectedModelID = capable.id
            }
            setStartImage(image.url)
            if request.prompt.isEmpty { request.prompt = image.prompt }
            selectedRecordID = nil
        }
        guard let pending = appState.pendingVideoReuse else { return }
        appState.pendingVideoReuse = nil
        if availableModels.contains(where: { $0.id == pending.modelID }) { selectedModelID = pending.modelID }
        request = pending.request
        if let image = request.startImage, !FileManager.default.fileExists(atPath: image.path) {
            request.startImage = nil
        }
        if let seed = pending.request.seed {
            seedText = String(seed)
            randomSeed = false
        }
        selectedRecordID = pending.recordID
    }

    // MARK: Results

    var recentRecords: [GenerationRecord] {
        Array(appState.gallery.records.lazy.filter { $0.kind == .video }.prefix(30))
    }

    var displayedRecord: GenerationRecord? {
        if let id = selectedRecordID, let record = appState.gallery.record(id: id) { return record }
        return recentRecords.first
    }

    private func modelChanged() {
        guard let model = selectedModel else { return }
        let keep = (request.prompt, request.startImage, request.codec, request.count)
        request = .defaults(for: model)
        (request.prompt, request.startImage, request.codec, request.count) = keep
        if let image = request.startImage, let size = Self.pixelSize(of: image) { matchAspect(width: size.width, height: size.height) }
    }
}
