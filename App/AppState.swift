import Foundation
import Observation
import SwiftData

/// App-wide state injected into the view hierarchy with `.environment(_:)`.
///
/// Holds what every feature needs: the user's settings, the detected hardware,
/// the memory budget derived from both, and the shared services. Feature-specific
/// state lives in each feature's view model.
@Observable
final class AppState {
    let settings: AppSettings
    /// Detected once at launch; hardware doesn't change while the app runs.
    let hardware: HardwareProfile
    let library: ModelLibrary
    let downloads: DownloadManager
    let runtime: PythonRuntime
    let gallery: GalleryStore
    let generationQueue: GenerationQueue
    @ObservationIgnored let imageBackend: PyTorchBackend
    /// Models the image engine holds in memory (Phase 5).
    let loadedModels: LoadedModels
    /// Set by "Reuse Settings" in the Gallery; the Image workspace picks it up.
    var pendingImageReuse: (modelID: String, request: ImageGenerationRequest, recordID: UUID?)?
    /// Same for the Music workspace.
    var pendingAudioReuse: (modelID: String, request: AudioGenerationRequest, recordID: UUID?)?
    /// Same for the Video workspace.
    var pendingVideoReuse: (modelID: String, request: VideoGenerationRequest, recordID: UUID?)?
    /// "Animate in Video" from the Gallery: a picture to start a video from.
    var pendingVideoStartImage: (url: URL, prompt: String)?
    /// "Restyle in Video" from the Gallery: the clip to use as the video-to-video source (Phase 6).
    var pendingVideoSource: (url: URL, prompt: String)?

    /// Optional Module A. Created at launch (cheap: no engine starts until a run does).
    @ObservationIgnored let training: TrainingService
    /// Optional Module B. Inert until a cloud job or Settings uses it.
    @ObservationIgnored let cloud: CloudService
    /// "Use in Image" after training: select this base model and add this LoRA.
    var pendingImageLoRA: (baseModelID: String, loraID: String)?

    /// Sparkle; disabled in development builds (no feed or key configured).
    let updates = UpdateController()
    @ObservationIgnored private(set) var crashReporter: CrashReporter!
    @ObservationIgnored let credentials: CredentialStore
    @ObservationIgnored let huggingFace: HuggingFaceSource
    @ObservationIgnored let civitai: CivitaiSource
    @ObservationIgnored let urlSource: URLModelSource
    @ObservationIgnored let localSource = LocalModelSource()
    /// Shared so every screen benefits from its per-revision cache.
    @ObservationIgnored let weightsInspector: ModelWeightsInspector
    /// Set when the library database couldn't be opened (shown in the Library).
    @ObservationIgnored let storeError: String?
    /// A test or preview instance: nothing it saves may land in the user's real folders.
    @ObservationIgnored let usesInMemoryStore: Bool

    init(
        settings: AppSettings = AppSettings(),
        hardware: HardwareProfile = HardwareInfoService.detectProfile(),
        credentials: CredentialStore = CredentialStore(),
        http: HTTPClient = URLSessionHTTPClient(),
        inMemoryStore: Bool = false,
        queueBackend: (any InferenceBackend)? = nil,
        runtimeLayout: RuntimeLayout = .standard
    ) {
        self.settings = settings
        self.usesInMemoryStore = inMemoryStore
        self.hardware = hardware
        self.credentials = credentials
        let huggingFace = HuggingFaceSource(http: http, credentials: credentials)
        self.huggingFace = huggingFace
        let civitai = CivitaiSource(http: http, credentials: credentials)
        self.civitai = civitai
        let urlSource = URLModelSource(http: http)
        self.urlSource = urlSource
        let localSource = self.localSource
        self.weightsInspector = ModelWeightsInspector(http: http)

        let container: ModelContainer
        var storeError: String?
        do {
            container = try LibraryStore.makeContainer(inMemory: inMemoryStore)
        } catch {
            // Keep the app usable; the Library explains that nothing will be saved.
            storeError = "The model library couldn\u{2019}t be opened (\(error.localizedDescription)). Downloads won\u{2019}t be remembered after you quit."
            container = try! LibraryStore.makeContainer(inMemory: true)
        }
        self.storeError = storeError
        let library = ModelLibrary(container: container)
        self.library = library
        self.downloads = DownloadManager(library: library, settings: settings) { kind in
            switch kind {
            case .huggingFace: return huggingFace
            case .civitai: return civitai
            case .url: return urlSource
            case .local: return localSource
            }
        }
        downloads.restore()

        let runtime = PythonRuntime(layout: runtimeLayout)
        self.runtime = runtime
        let backend = PyTorchBackend(runtime: runtime)
        self.imageBackend = backend
        self.loadedModels = LoadedModels(library: library, backend: backend)
        let gallery = GalleryStore(container: container)
        self.gallery = gallery
        self.generationQueue = GenerationQueue(backend: queueBackend ?? backend, gallery: gallery, settings: settings, chipName: hardware.chipName) {
            AppState.outputDirectory(for: .now)
        }
        let training = TrainingService(context: library.context, runtime: runtime, library: library, settings: settings,
                                       configs: backend.configs)
        self.training = training
        let cloud = CloudService(context: library.context, settings: settings, credentials: credentials, http: http)
        self.cloud = cloud
        generationQueue.cloudBackend = CloudBackend(service: cloud, library: library, configs: backend.configs)
        training.cloud = cloud
        crashReporter = CrashReporter(settings: settings)
        let queue = generationQueue
        training.generationIsBusy = { queue.current != nil || queue.activeHold != nil }
        training.freeGenerationMemory = { await backend.unload() }
        // Several models may stay loaded, within the memory budget (Phase 5).
        backend.budgetBytes = { [weak self] in self?.memoryBudget.usableBytes }
        generationQueue.blockedReason = { [weak training] in
            guard let live = training?.live, !live.inCloud else { return nil }
            return "Training is using the GPU (step \(live.step) of \(live.total)). Pause or stop it in Train, then generate."
        }
        generationQueue.onModelUsed = { [weak library] id in
            if let model = library?.model(id: id) { library?.markUsed(model) }
        }
    }

    /// Where generated files are saved, one folder per day.
    nonisolated static func outputDirectory(for date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Outputs/\(formatter.string(from: date))", isDirectory: true)
    }

    // MARK: Workspace drafts

    /// Each creation workspace keeps one view model for the app's lifetime, so a prompt,
    /// settings and the selected result survive switching to another screen and back.
    @ObservationIgnored private var imageDraft: ImageGenerationViewModel?
    @ObservationIgnored private var videoDraft: VideoGenerationViewModel?
    @ObservationIgnored private var audioDraft: MusicGenerationViewModel?

    @ObservationIgnored private var discoverDraft: DiscoverViewModel?

    /// Workflow Studio: the open workflow and its files. Created on first use.
    @ObservationIgnored private var workflowDraft: WorkflowSession?

    var workflowSession: WorkflowSession {
        if let workflowDraft { return workflowDraft }
        // Test and preview instances (in-memory library) never touch the real autosave folder.
        let session = WorkflowSession(settings: settings, autosaveFolder: usesInMemoryStore
            ? FileManager.default.temporaryDirectory.appendingPathComponent("ModelForgeAutosave-\(UUID().uuidString)") : nil)
        session.catalog = { [unowned self] in StaticModelCatalog.library(self.library, backend: self.imageBackend) }
        workflowDraft = session
        return session
    }

    @ObservationIgnored private var linkedFoldersDraft: LinkedFolders?
    @ObservationIgnored private var modelMoverDraft: ModelMover?

    /// Model folders linked in place (Phase 4).
    var linkedFolders: LinkedFolders {
        if let linkedFoldersDraft { return linkedFoldersDraft }
        let folders = LinkedFolders(settings: settings, library: library, inspector: weightsInspector)
        linkedFoldersDraft = folders
        return folders
    }

    /// Moves downloaded models when the models folder changes (Phase 4).
    var modelMover: ModelMover {
        if let modelMoverDraft { return modelMoverDraft }
        let mover = ModelMover(library: library)
        modelMoverDraft = mover
        return mover
    }

    /// At launch: link new files in linked folders, and profile every model in the background so
    /// the Library and pickers never wait on file reads.
    func refreshModelsInBackground() {
        let models = library.models.compactMap(RunnableModel.init)
        Task.detached(priority: .utility) { for model in models { _ = model.profile } }
        if !settings.linkedModelFolders.isEmpty, !usesInMemoryStore {
            Task { await linkedFolders.rescan() }
        }
    }

    @ObservationIgnored private var workflowRunsDraft: WorkflowRunController?
    /// The workflow runner if it exists (without creating it).
    var startedWorkflowRuns: WorkflowRunController? { workflowRunsDraft }

    /// Runs workflows on the engine, through the shared generation queue. Created on first use.
    var workflowRuns: WorkflowRunController {
        if let workflowRunsDraft { return workflowRunsDraft }
        let controller = WorkflowRunController(
            queue: generationQueue, gallery: gallery, galleryFolder: { AppState.outputDirectory(for: .now) },
            resolveModel: { [unowned self] id in self.library.model(id: id).flatMap(RunnableModel.init) },
            budget: { [unowned self] in self.memoryBudget })
        controller.engineReady = { [unowned self] in self.runtime.status(of: .diffusers).isReady }
        controller.engine.imageEngine = imageBackend
        controller.catalog = { [unowned self] in StaticModelCatalog.library(self.library, backend: self.imageBackend) }
        if usesInMemoryStore {
            controller.runsRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ModelForgeRuns-\(UUID().uuidString)")
        } else {
            RunFolders.removeOld()
        }
        controller.markInterruptedRuns()
        workflowRunsDraft = controller
        return controller
    }

    func discoverWorkspace() -> DiscoverViewModel {
        if let discoverDraft { return discoverDraft }
        let model = DiscoverViewModel(sources: { [unowned self] in self.source(for: $0) }, inspector: weightsInspector)
        discoverDraft = model
        return model
    }

    func imageWorkspace() -> ImageGenerationViewModel {
        if let imageDraft { return imageDraft }
        let model = ImageGenerationViewModel(appState: self)
        imageDraft = model
        return model
    }

    func videoWorkspace() -> VideoGenerationViewModel {
        if let videoDraft { return videoDraft }
        let model = VideoGenerationViewModel(appState: self)
        videoDraft = model
        return model
    }

    func audioWorkspace() -> MusicGenerationViewModel {
        if let audioDraft { return audioDraft }
        let model = MusicGenerationViewModel(appState: self)
        audioDraft = model
        return model
    }

    /// Recomputed whenever the safety-margin setting changes, so every badge
    /// in the app updates live.
    var memoryBudget: MemoryBudget {
        MemoryBudget(hardware: hardware, safetyMarginPercent: settings.memorySafetyMarginPercent)
    }

    func source(for kind: ModelSourceKind) -> any ModelSource {
        switch kind {
        case .huggingFace: return huggingFace
        case .civitai: return civitai
        case .url: return urlSource
        case .local: return localSource
        }
    }
}
