import AppKit
import Foundation
import Observation

/// State for the Image workspace: chosen model, settings, LoRAs and start image.
/// Jobs run in `GenerationQueue`; results live in the Gallery.
@Observable
final class ImageGenerationViewModel {
    var selectedModelID: String? {
        didSet { if selectedModelID != oldValue { modelChanged() } }
    }
    var request = ImageGenerationRequest(prompt: "", width: 1024, height: 1024, steps: 25, guidance: 7)
    var randomSeed = true
    var seedText = ""
    /// The Gallery record shown on the canvas when nothing is running.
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
    /// Set when the estimate says the job won't fit; the view asks for confirmation.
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

    /// Installed image models (LoRAs are listed separately).
    var availableModels: [RunnableModel] {
        appState.library.models.compactMap(RunnableModel.init).filter { $0.mediaKind == .image && !$0.isLoRA }
    }

    var selectedModel: RunnableModel? { availableModels.first { $0.id == selectedModelID } }

    var support: BackendSupport? { selectedModel.map(appState.imageBackend.support(for:)) }

    var schedulers: [ImageScheduler] { ImageScheduler.available(for: selectedModel?.architecture ?? .unknown) }

    /// Installed LoRAs made for the selected model's family (or of unknown family).
    var compatibleLoRAs: [RunnableModel] {
        let architecture = selectedModel?.architecture ?? .unknown
        return appState.library.loras.compactMap(RunnableModel.init).filter {
            ($0.architecture == architecture || $0.architecture == .unknown) && !request.loras.map(\.id).contains($0.id)
        }
    }

    // MARK: Memory

    /// Estimate for the current settings, LoRAs included. Recomputed on every change.
    var estimate: MemoryEstimate? {
        guard let model = selectedModel else { return nil }
        var estimate = MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: .image,
                                                settings: request.estimateSettings(for: model.architecture))
        let loraBytes = request.loras.reduce(UInt64(0)) { $0 + $1.sizeBytes }
        if loraBytes > 0 {
            estimate.weightsBytes += loraBytes
            estimate.recommendedBytes += loraBytes
            estimate.minimumBytes += loraBytes
            estimate.lines.insert(EstimateLine(label: "LoRAs (\(request.loras.count))", bytes: loraBytes), at: max(0, estimate.lines.count - 2))
        }
        return estimate
    }

    var tier: CompatibilityTier? { estimate.map(appState.memoryBudget.tier(for:)) }

    var memorySuggestion: String? {
        guard let model = selectedModel else { return nil }
        return MemoryAdvice.suggestion(report: WeightsReport(architecture: model.architecture, variants: [model.variant], sourceDescription: ""),
                                       currentVariant: 0, mediaKind: .image,
                                       settings: request.estimateSettings(for: model.architecture), budget: appState.memoryBudget)
    }

    // MARK: Generating

    var engineReady: Bool { appState.runtime.status(of: .diffusers).isReady }

    /// Shown under the seed field; blocks Generate until fixed.
    var seedError: String? { SeedInput.error(seedText, random: randomSeed) }

    var canGenerate: Bool {
        selectedModel != nil && seedError == nil && (engineReady || cloudRun.target == .cloud)
            && (support == .supported || cloudRun.target == .cloud)
            && !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Why Generate is unavailable, in words shown next to the button; nil when ready.
    var generateBlocker: String? {
        if availableModels.isEmpty { return "Install an image model to start." }
        guard selectedModel != nil else { return "Choose a model." }
        let local = cloudRun.target != .cloud
        if local && !engineReady { return "Finish setting up the engine to generate on this Mac." }
        if local, case .unsupported? = support { return "This model can\u{2019}t run on this Mac. Choose another model." }
        if request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a prompt to generate." }
        if let seedError { return seedError }
        if estimate == nil { return "Checking how much memory this needs\u{2026}" }
        return canGenerate ? nil : "Not ready to generate yet."
    }

    /// What Generate will queue, e.g. "1024 × 1024 · 1 image · This Mac".
    var runSummary: String {
        let count = request.batchSize == 1 ? "1 image" : "\(request.batchSize) images"
        return "\(request.width) \u{00D7} \(request.height) \u{00B7} \(count) \u{00B7} \(cloudRun.targetSummary)"
    }

    /// Canvas zoom: fit (false) or actual size (true).
    var actualSize = false

    /// Asks the inspector to focus the prompt (from the canvas's empty state).
    var promptFocusRequest = 0

    /// Adds a job to the queue. If the estimate says it won't fit, asks first
    /// (unless `confirmed`), with a concrete suggestion.
    func generate(confirmed: Bool = false) {
        guard canGenerate, let model = selectedModel, let estimate else { return }
        if cloudRun.target == .cloud {
            cloudRun.requestConfirmation(uploads: cloudUploads)
            return
        }
        if !confirmed, appState.memoryBudget.tier(for: estimate) == .insufficient {
            memoryWarning = FriendlyMessages.insufficientMemory(modelName: model.name, estimate: estimate, budget: appState.memoryBudget,
                                                                suggestion: memorySuggestion ?? "Try a smaller size or fewer images per run.")
            return
        }
        var job = request
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(job, model: model, estimatedBytes: estimate.recommendedBytes)
        selectedRecordID = nil
    }

    // MARK: Cloud

    var cloudInputs: CloudRunInputs? {
        guard let model = selectedModel, let estimate else { return nil }
        return CloudRunInputs(modelID: model.id, media: .image, prompt: request.prompt, width: request.width, height: request.height,
                       count: request.batchSize, steps: request.steps, frames: 0, durationSeconds: 0,
                       hasStartImage: request.initImage != nil, loraCount: request.loras.count, estimateBytes: estimate.recommendedBytes)
    }

    var hostedRequest: HostedRequest? {
        guard let model = selectedModel else { return nil }
        _ = model
        return HostedRequest(image: request)
    }

    private var cloudUploads: [String] {
        var list = ["Your prompt and settings"]
        if request.initImage != nil { list.append("Your start picture") }
        if !request.loras.isEmpty { list.append("\(request.loras.count) LoRA file\(request.loras.count == 1 ? "" : "s")") }
        return list
    }

    /// After the user confirmed the cloud cost.
    func enqueueCloud(_ options: CloudRunOptions) {
        guard let model = selectedModel, let estimate else { return }
        var job = request
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(.image(job), model: model, estimatedBytes: estimate.recommendedBytes, cloud: options)
        selectedRecordID = nil
    }

    func cancelCurrent() {
        if let current = appState.generationQueue.current(.image) { appState.generationQueue.cancel(current) }
    }

    func randomizeSeed() {
        seedText = String(UInt32.random(in: 0...UInt32.max))
        randomSeed = false
    }

    // MARK: LoRAs & start image

    func addLoRA(_ lora: RunnableModel) {
        guard let file = lora.loraFile else { return }
        request.loras.append(LoRASelection(id: lora.id, name: lora.name, path: file, weight: 0.8, sizeBytes: lora.variant.diskBytes))
        // A LoRA trained here only shows what it learned when its trigger word is in the prompt.
        if let descriptor = appState.library.model(id: lora.id)?.descriptor,
           descriptor.tags.contains(TrainingService.trainedTag),
           let trigger = descriptor.triggerWords?.first, !trigger.isEmpty,
           !request.prompt.localizedCaseInsensitiveContains(trigger) {
            request.prompt = request.prompt.isEmpty ? "\(trigger), " : "\(trigger), \(request.prompt)"
        }
    }

    /// "Use in Image" from a finished training run: its base model with the new LoRA.
    private func consumePendingLoRA() {
        guard let pending = appState.pendingImageLoRA else { return }
        appState.pendingImageLoRA = nil
        if availableModels.contains(where: { $0.id == pending.baseModelID }) {
            selectedModelID = pending.baseModelID
        }
        guard !request.loras.contains(where: { $0.id == pending.loraID }),
              let installed = appState.library.model(id: pending.loraID), let lora = RunnableModel(installed) else { return }
        addLoRA(lora)
    }

    func removeLoRA(_ id: String) {
        request.loras.removeAll { $0.id == id }
    }

    /// Copies the picture into ModelForge's inputs folder so reusing the
    /// settings later still works if the original moves.
    func setInitImage(_ url: URL) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Inputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension.isEmpty ? "png" : url.pathExtension)")
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            request.initImage = copy
        } catch {
            request.initImage = url
        }
    }

    func clearInitImage() { request.initImage = nil }

    // MARK: Reuse

    /// Applies settings sent from the Gallery ("Reuse Settings").
    func consumePendingReuse() {
        consumePendingLoRA()
        guard let pending = appState.pendingImageReuse else { return }
        appState.pendingImageReuse = nil
        if availableModels.contains(where: { $0.id == pending.modelID }) {
            selectedModelID = pending.modelID
        }
        request = pending.request
        // LoRAs that were deleted since can't be reused.
        request.loras.removeAll { !FileManager.default.fileExists(atPath: $0.path.path) }
        if let initImage = request.initImage, !FileManager.default.fileExists(atPath: initImage.path) {
            request.initImage = nil
        }
        selectedRecordID = pending.recordID
        if let seed = pending.request.seed {
            seedText = String(seed)
            randomSeed = false
        }
    }

    // MARK: Results

    var recentRecords: [GenerationRecord] {
        Array(appState.gallery.records.lazy.filter { $0.kind == .image }.prefix(40))
    }

    var displayedRecord: GenerationRecord? {
        if let id = selectedRecordID, let record = appState.gallery.record(id: id) { return record }
        return recentRecords.first
    }

    // MARK: Private

    private func modelChanged() {
        guard let model = selectedModel else { return }
        let keep = (request.prompt, request.negativePrompt, request.initImage, request.strength)
        request = .defaults(for: model)
        (request.prompt, request.negativePrompt, request.initImage, request.strength) = keep
        // LoRAs and samplers are family-specific, so they reset with the model.
    }
}
