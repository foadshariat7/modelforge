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
    /// After Reuse Settings: add-ons that aren't installed any more.
    var reuseNotice: String?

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
        appState.library.models.compactMap(RunnableModel.init).filter { $0.mediaKind == .image && $0.isSelectableBaseModel }
    }

    var selectedModel: RunnableModel? { availableModels.first { $0.id == selectedModelID } }

    var support: BackendSupport? { selectedModel.map(appState.imageBackend.support(for:)) }

    var schedulers: [ImageScheduler] { ImageScheduler.available(for: selectedModel?.architecture ?? .unknown) }

    /// Installed LoRAs made for the selected model's family (or of unknown family).
    var compatibleLoRAs: [RunnableModel] {
        let model = selectedModel
        return appState.library.loras.compactMap(RunnableModel.init).filter { lora in
            (model?.fits(lora: lora) ?? true) && !request.loras.map(\.id).contains(lora.id)
        }
    }

    /// Installed standalone VAEs that can decode for the selected model (Phase 5).
    var compatibleVAEs: [RunnableModel] {
        guard let model = selectedModel else { return [] }
        return appState.library.models.compactMap(RunnableModel.init).filter {
            $0.profile.category == .vae && model.vaeProblem($0) == nil
        }
    }

    /// Installed embeddings made for the selected model's text encoder.
    var compatibleEmbeddings: [RunnableModel] {
        guard let model = selectedModel else { return [] }
        let chosen = Set((request.embeddings ?? []).map(\.id))
        return appState.library.models.compactMap(RunnableModel.init).filter {
            $0.profile.category == .embedding && model.embeddingProblem($0) == nil && !chosen.contains($0.id)
        }
    }

    /// Installed ControlNets made for the selected model's family.
    var compatibleControlNets: [RunnableModel] {
        guard let model = selectedModel else { return [] }
        return appState.library.models.compactMap(RunnableModel.init).filter {
            $0.profile.category == .controlNet && model.controlNetProblem($0) == nil
        }
    }

    var supportsControlNet: Bool {
        selectedModel.map { ImageFamilies.adapter(for: $0.architecture).supportsControlNet } ?? false
    }

    /// The guide image chosen before a ControlNet (or kept when switching ControlNets).
    var guideImage: URL?

    /// Chooses the ControlNet (nil: none). Keeps the guide image.
    func setControlNet(_ id: String?) {
        guard let id, let controlNet = compatibleControlNets.first(where: { $0.id == id }) else {
            request.control = nil
            return
        }
        let image = request.control?.image ?? guideImage
        guard let image else {
            pendingControlNetID = id
            return
        }
        request.control = ControlSelection(id: controlNet.id, name: controlNet.name, folder: controlNet.folder, image: image,
                                           strength: request.control?.strength ?? 1, detectEdges: request.control?.detectEdges ?? true,
                                           sizeBytes: controlNet.variant.diskBytes)
    }

    /// A ControlNet chosen before its guide image.
    var pendingControlNetID: String?
    var selectedControlNetID: String? { request.control?.id ?? pendingControlNetID }

    func setGuideImage(_ url: URL) {
        guideImage = Self.keepCopy(of: url)
        if request.control != nil {
            request.control?.image = guideImage!
        } else if let pending = pendingControlNetID {
            pendingControlNetID = nil
            setControlNet(pending)
        }
    }

    func clearGuide() {
        request.control = nil
        guideImage = nil
        pendingControlNetID = nil
    }

    var supportsAddOns: Bool {
        guard let model = selectedModel else { return false }
        let family = ImageFamilies.adapter(for: model.architecture)
        return family.supportsVAESwap || family.supportsEmbeddings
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
        // A ControlNet is loaded beside the model.
        if let control = request.control, control.sizeBytes > 0 {
            estimate.weightsBytes += control.sizeBytes
            estimate.recommendedBytes += control.sizeBytes
            estimate.minimumBytes += control.sizeBytes
            estimate.lines.insert(EstimateLine(label: "ControlNet (\(control.name))", bytes: control.sizeBytes), at: max(0, estimate.lines.count - 2))
        }
        // A standalone VAE is loaded beside the model's own.
        if let vae = request.vae, vae.sizeBytes > 0 {
            estimate.weightsBytes += vae.sizeBytes
            estimate.recommendedBytes += vae.sizeBytes
            estimate.minimumBytes += vae.sizeBytes
            estimate.lines.insert(EstimateLine(label: "VAE (\(vae.name))", bytes: vae.sizeBytes), at: max(0, estimate.lines.count - 2))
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

    /// A standalone VAE and embeddings are files on this Mac; cloud runs don't take them yet.
    var cloudAddOnProblem: String? {
        guard cloudRun.target == .cloud, request.vae != nil || !(request.embeddings ?? []).isEmpty || request.control != nil else { return nil }
        return "A custom VAE, embeddings and ControlNets run on this Mac only. Remove them or run on This Mac."
    }

    /// A ControlNet needs a guide image, and can't be combined with a start image yet.
    var guideProblem: String? {
        if pendingControlNetID != nil && request.control == nil { return "Choose a guide image for the ControlNet, or turn it off." }
        if request.control != nil && request.initImage != nil { return "Use either a start image or a guide image, not both." }
        return nil
    }

    var canGenerate: Bool {
        selectedModel != nil && seedError == nil && cloudAddOnProblem == nil && guideProblem == nil && (engineReady || cloudRun.target == .cloud)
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
        if let cloudAddOnProblem { return cloudAddOnProblem }
        if let guideProblem { return guideProblem }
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

    /// Opens these settings as a workflow in Workflow Studio (Phase 5).
    func openAsWorkflow() {
        guard let model = selectedModel else { return }
        var job = request
        job.seed = randomSeed ? nil : SeedInput.value(seedText, random: false)
        appState.workflowSession.openNew(ImageGraph.workflow(for: job, model: model, name: GalleryCommands.workflowName(for: job.prompt)))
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

    /// Chooses a standalone VAE (nil: the model's own).
    func setVAE(_ id: String?) {
        guard let id, let vae = compatibleVAEs.first(where: { $0.id == id }) else {
            request.vae = nil
            return
        }
        request.vae = vae.vaeSelection
    }

    /// Adds an embedding and puts its word into the prompt (or what to avoid).
    func addEmbedding(_ embedding: RunnableModel, negative: Bool) {
        guard let selection = embedding.embeddingSelection else { return }
        var list = request.embeddings ?? []
        guard !list.contains(where: { $0.id == selection.id }) else { return }
        list.append(selection)
        request.embeddings = list
        if negative {
            if !request.negativePrompt.contains(selection.token) {
                request.negativePrompt = request.negativePrompt.isEmpty ? selection.token : "\(request.negativePrompt), \(selection.token)"
            }
        } else if !request.prompt.contains(selection.token) {
            request.prompt = request.prompt.isEmpty ? selection.token : "\(request.prompt), \(selection.token)"
        }
    }

    func removeEmbedding(_ id: String) {
        request.embeddings?.removeAll { $0.id == id }
        if request.embeddings?.isEmpty == true { request.embeddings = nil }
    }

    /// Copies the picture into ModelForge's inputs folder so reusing the
    /// settings later still works if the original moves.
    func setInitImage(_ url: URL) {
        request.initImage = Self.keepCopy(of: url)
    }

    /// A copy in ModelForge's inputs folder (the original if copying fails).
    static func keepCopy(of url: URL) -> URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Inputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The original name stays readable; a short suffix keeps copies apart.
        let stem = url.deletingPathExtension().lastPathComponent
        let copy = folder.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6)).\(url.pathExtension.isEmpty ? "png" : url.pathExtension)")
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        } catch {
            return url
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
        // LoRAs, VAEs and embeddings that were deleted since can't be reused; say which.
        var missing: [String] = request.loras.filter { !FileManager.default.fileExists(atPath: $0.path.path) }.map(\.name)
        request.loras.removeAll { !FileManager.default.fileExists(atPath: $0.path.path) }
        if let vae = request.vae, !FileManager.default.fileExists(atPath: vae.folder.appendingPathComponent(vae.singleFile ?? "").path) {
            missing.append(vae.name)
            request.vae = nil
        }
        if let embeddings = request.embeddings {
            missing += embeddings.filter { !FileManager.default.fileExists(atPath: $0.path.path) }.map(\.name)
            request.embeddings = embeddings.filter { FileManager.default.fileExists(atPath: $0.path.path) }
            if request.embeddings?.isEmpty == true { request.embeddings = nil }
        }
        if let control = request.control {
            if !FileManager.default.fileExists(atPath: control.folder.path) {
                missing.append(control.name)
                request.control = nil
            } else if !FileManager.default.fileExists(atPath: control.image.path) {
                missing.append("the guide image")
                request.control = nil
            } else {
                guideImage = control.image
            }
        }
        reuseNotice = missing.isEmpty ? nil
            : "Not installed any more, so left out: \(missing.joined(separator: ", "))."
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
        // LoRAs, samplers, VAEs, embeddings and ControlNets are family-specific, so they reset with
        // the model (the guide picture is kept for the next ControlNet).
        reuseNotice = nil
        pendingControlNetID = nil
    }
}
