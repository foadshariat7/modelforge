import Foundation
import Observation

/// State for the Music workspace. Jobs share the generation queue with images.
@Observable
final class MusicGenerationViewModel {
    var selectedModelID: String? {
        didSet { if selectedModelID != oldValue { modelChanged() } }
    }
    var request = AudioGenerationRequest(prompt: "", durationSeconds: 10, guidance: 3, steps: 0)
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
        appState.library.models.compactMap(RunnableModel.init).filter { $0.mediaKind == .audio && $0.isSelectableBaseModel }
    }

    var selectedModel: RunnableModel? { availableModels.first { $0.id == selectedModelID } }
    var support: BackendSupport? { selectedModel.map(appState.imageBackend.support(for:)) }
    var maxDuration: Double { AudioGenerationRequest.maxDuration(for: selectedModel?.architecture ?? .musicGen) }
    var isMusicGen: Bool { selectedModel?.architecture == .musicGen || (selectedModel != nil && !request.usesSteps) }
    var supportsNegativePrompt: Bool { !isMusicGen }

    var referenceHelp: String {
        guard let model = selectedModel else { return "" }
        if model.name.lowercased().contains("melody") { return "The music follows this clip\u{2019}s melody." }
        return model.architecture == .stableAudio ? "Generation starts from this audio." : "The music continues from the end of this clip."
    }

    // MARK: Memory

    var estimate: MemoryEstimate? {
        guard let model = selectedModel else { return nil }
        return MemoryEstimator.estimate(variant: model.variant, architecture: model.architecture, mediaKind: .audio,
                                        settings: request.estimateSettings(for: model.architecture))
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
        if availableModels.isEmpty { return "Install an audio model to start." }
        guard selectedModel != nil else { return "Choose a model." }
        let local = cloudRun.target != .cloud
        if local && !engineReady { return "Finish setting up the engine to generate on this Mac." }
        if local, case .unsupported? = support { return "This model can\u{2019}t run on this Mac. Choose another model." }
        if request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Describe the sound to generate." }
        if let seedError { return seedError }
        if estimate == nil { return "Checking how much memory this needs\u{2026}" }
        return canGenerate ? nil : "Not ready to generate yet."
    }

    /// What Generate will queue, e.g. "10 s · 1 track · WAV · This Mac".
    var runSummary: String {
        let tracks = request.count == 1 ? "1 track" : "\(request.count) tracks"
        return "\(Int(request.durationSeconds.rounded())) s \u{00B7} \(tracks) \u{00B7} \(request.format.title) \u{00B7} \(cloudRun.targetSummary)"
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
                                                                suggestion: "Try a shorter duration, fewer variations, or a smaller model.")
            return
        }
        var job = request
        job.durationSeconds = min(job.durationSeconds, maxDuration)
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(.audio(job), model: model, estimatedBytes: estimate.recommendedBytes)
        selectedRecordID = nil
    }

    // MARK: Cloud

    var cloudInputs: CloudRunInputs? {
        guard let model = selectedModel, let estimate else { return nil }
        return CloudRunInputs(modelID: model.id, media: .audio, prompt: request.prompt, width: 0, height: 0,
                       count: request.count, steps: request.steps, frames: 0, durationSeconds: min(request.durationSeconds, maxDuration),
                       hasStartImage: request.referenceAudio != nil, loraCount: 0, estimateBytes: estimate.recommendedBytes)
    }

    var hostedRequest: HostedRequest? {
        guard let model = selectedModel else { return nil }
        _ = model
        return HostedRequest(audio: request)
    }

    private var cloudUploads: [String] {
        var list = ["Your prompt and settings"]
        if request.referenceAudio != nil { list.append("Your reference audio") }
        return list
    }

    /// After the user confirmed the cloud cost.
    func enqueueCloud(_ options: CloudRunOptions) {
        guard let model = selectedModel, let estimate else { return }
        var job = request
        job.durationSeconds = min(job.durationSeconds, maxDuration)
        job.seed = SeedInput.value(seedText, random: randomSeed)
        appState.generationQueue.enqueue(.audio(job), model: model, estimatedBytes: estimate.recommendedBytes, cloud: options)
        selectedRecordID = nil
    }

    func cancelCurrent() {
        if let current = appState.generationQueue.current(.audio) { appState.generationQueue.cancel(current) }
    }

    func randomizeSeed() {
        seedText = String(UInt32.random(in: 0...UInt32.max))
        randomSeed = false
    }

    /// Copies the clip into ModelForge's inputs folder so reuse keeps working.
    func setReferenceAudio(_ url: URL) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Inputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension.isEmpty ? "wav" : url.pathExtension)")
        request.referenceAudio = (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : url
    }

    func consumePendingReuse() {
        guard let pending = appState.pendingAudioReuse else { return }
        appState.pendingAudioReuse = nil
        if availableModels.contains(where: { $0.id == pending.modelID }) { selectedModelID = pending.modelID }
        request = pending.request
        if let reference = request.referenceAudio, !FileManager.default.fileExists(atPath: reference.path) {
            request.referenceAudio = nil
        }
        if let seed = pending.request.seed {
            seedText = String(seed)
            randomSeed = false
        }
        selectedRecordID = pending.recordID
    }

    // MARK: Results

    var recentRecords: [GenerationRecord] {
        Array(appState.gallery.records.lazy.filter { $0.kind == .audio }.prefix(30))
    }

    var displayedRecord: GenerationRecord? {
        if let id = selectedRecordID, let record = appState.gallery.record(id: id) { return record }
        return recentRecords.first
    }

    private func modelChanged() {
        guard let model = selectedModel else { return }
        let keep = (request.prompt, request.negativePrompt, request.format, request.count, request.referenceAudio)
        request = .defaults(for: model)
        (request.prompt, request.negativePrompt, request.format, request.count, request.referenceAudio) = keep
        request.durationSeconds = min(request.durationSeconds, maxDuration)
    }
}
