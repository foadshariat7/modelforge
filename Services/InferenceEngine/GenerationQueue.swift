import AppKit
import Foundation
import Observation

/// Runs generation jobs (images, video and music) one at a time, in order: they share the GPU.
///
/// The UI adds jobs and observes them; finished jobs become `GenerationRecord`s
/// in the Gallery. After the queue goes idle, the model is unloaded on a timer
/// (Settings → "Free model memory after") so it doesn't hold memory forever.
@Observable
final class GenerationQueue {
    /// Who asked for a job.
    enum Origin: Equatable, Sendable {
        /// The Image, Video or Audio screen.
        case workspace
        /// A node of a running workflow.
        case workflow(name: String, runID: UUID, node: NodeID)

        var isWorkspace: Bool { self == .workspace }
        var workflowName: String? { if case .workflow(let name, _, _) = self { return name } else { return nil } }
        var runID: UUID? { if case .workflow(_, let runID, _) = self { return runID } else { return nil } }
    }

    /// A workflow run that holds the engine for its fine-grained nodes (Phase 5): queued like a
    /// job, then the engine is its own until it lets go. Its own coarse jobs still run meanwhile.
    final class EngineHold {
        let runID: UUID
        let name: String
        let createdAt = Date()
        fileprivate var continuation: CheckedContinuation<Void, Error>?
        init(runID: UUID, name: String) {
            self.runID = runID
            self.name = name
        }
    }

    /// Where a finished job's result goes.
    enum Destination: Equatable, Sendable {
        /// Added to the Gallery (the workspaces).
        case gallery
        /// Handed back to whoever enqueued it, unsaved (`Job.result`); a workflow's Save node
        /// decides what reaches the Gallery.
        case caller
    }

    @Observable
    final class Job: Identifiable {
        enum State: Equatable {
            case queued, startingEngine, loadingModel, generating, completed, cancelled
            case failed(String)

            var isActive: Bool { [.queued, .startingEngine, .loadingModel, .generating].contains(self) }
            var isRunning: Bool { [.startingEngine, .loadingModel, .generating].contains(self) }
        }

        let id = UUID()
        let payload: GenerationPayload
        let model: RunnableModel
        let target: RunTarget
        let estimatedBytes: UInt64
        let createdAt = Date()
        var state: State = .queued
        var step = 0
        var totalSteps: Int
        var preview: NSImage?
        var stepStartedAt: Date?
        var memoryCurrent: UInt64?
        var memoryPeak: UInt64?
        var recordID: UUID?
        /// After the steps: "decoding" or "encoding" (video).
        var phase: String?
        /// Why it failed, for recovery actions.
        var failure: GenerationError?
        /// Cancel was requested while it ran. Set once; a result that arrives afterwards
        /// ends the job as cancelled and isn't added to the Gallery.
        var cancelRequested = false
        /// Where the engine writes the files (nil: the Gallery folder).
        var outputDirectory: URL?
        /// Cloud jobs: where it runs and the confirmed estimate.
        let cloud: CloudRunOptions?
        /// Cloud jobs: what's happening outside the steps ("Waiting for a GPU…").
        var statusText: String?
        /// The output was made but saving it to the Gallery failed: its files are on disk,
        /// and `saveAgain` can retry without generating again.
        var unsavedRecord: GenerationRecord?
        let origin: Origin
        let destination: Destination
        /// `.caller` jobs: the finished, unsaved record (its files are on disk).
        var result: GenerationRecord?
        /// `.caller` jobs: told when the job ends (completed, failed or cancelled).
        @ObservationIgnored var onFinish: ((Job) -> Void)?
        /// `.caller` jobs: every engine event, as it arrives.
        @ObservationIgnored var onEvent: ((GenerationEvent) -> Void)?

        init(payload: GenerationPayload, model: RunnableModel, target: RunTarget, estimatedBytes: UInt64, cloud: CloudRunOptions? = nil,
             origin: Origin = .workspace, destination: Destination = .gallery) {
            self.payload = payload
            self.model = model
            self.target = target
            self.estimatedBytes = estimatedBytes
            self.totalSteps = payload.totalSteps
            self.cloud = cloud
            self.origin = origin
            self.destination = destination
        }

        var kind: GenerationRecord.Kind { payload.kind }
        var imageRequest: ImageGenerationRequest? { if case .image(let request) = payload { return request } else { return nil } }
        var audioRequest: AudioGenerationRequest? { if case .audio(let request) = payload { return request } else { return nil } }
        var videoRequest: VideoGenerationRequest? { if case .video(let request) = payload { return request } else { return nil } }

        /// Seconds left, from the average time per completed step.
        var secondsRemaining: Double? {
            guard state == .generating, phase == nil, step > 0, let stepStartedAt else { return nil }
            return Date().timeIntervalSince(stepStartedAt) / Double(step) * Double(max(0, totalSteps - step))
        }
    }

    private(set) var jobs: [Job] = []
    /// The workflow run holding the engine, if any.
    private(set) var activeHold: EngineHold?
    /// Runs waiting for the engine, in order.
    private(set) var waitingHolds: [EngineHold] = []

    @ObservationIgnored private let backend: any InferenceBackend
    /// Runs jobs whose target is `.cloud` (Optional Module B).
    @ObservationIgnored var cloudBackend: CloudBackend?
    @ObservationIgnored private let gallery: GalleryStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let outputDirectory: () -> URL
    @ObservationIgnored private let chipName: String
    @ObservationIgnored private var runner: Task<Void, Never>?
    /// The runner waiting for new work while a hold is active.
    @ObservationIgnored private var waiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var idleUnload: Task<Void, Never>?
    @ObservationIgnored var calibrationURL: URL = CalibrationLog.defaultURL
    /// Tests shorten the idle-unload delay.
    @ObservationIgnored var idleUnloadDelayOverride: Duration?
    /// Set while something else needs the GPU (training): jobs fail fast with this message.
    @ObservationIgnored var blockedReason: () -> String? = { nil }
    /// Called after a model is used (the library marks "last used").
    @ObservationIgnored var onModelUsed: (String) -> Void = { _ in }

    init(backend: any InferenceBackend, gallery: GalleryStore, settings: AppSettings, chipName: String,
         outputDirectory: @escaping () -> URL) {
        self.backend = backend
        self.gallery = gallery
        self.settings = settings
        self.chipName = chipName
        self.outputDirectory = outputDirectory
    }

    var current: Job? { jobs.first { $0.state.isRunning } }
    var pending: [Job] { jobs.filter { $0.state == .queued } }
    var activeCount: Int { jobs.filter { $0.state.isActive }.count }

    // The per-kind views belong to the workspaces: a workflow's jobs show in Workflow Studio,
    // not as the Image screen's progress or failure. `current` still counts them (the GPU is busy).
    func current(_ kind: GenerationRecord.Kind) -> Job? { current.flatMap { $0.kind == kind && $0.origin.isWorkspace ? $0 : nil } }
    func activeCount(_ kind: GenerationRecord.Kind) -> Int {
        jobs.filter { $0.state.isActive && $0.kind == kind && $0.origin.isWorkspace }.count
    }
    /// Jobs from running workflows that are queued or running, and runs holding or waiting for the engine.
    var workflowActiveCount: Int {
        let holds = waitingHolds.count + (activeHold == nil ? 0 : 1)
        let heldRun = activeHold?.runID
        return jobs.filter { $0.state.isActive && !$0.origin.isWorkspace && $0.origin.runID != heldRun }.count + holds
    }
    /// The workflow using the engine, for "Waiting for …" messages.
    var engineHolderName: String? { activeHold?.name }
    /// The most recent finished job of a kind (to show failures).
    func lastFinished(_ kind: GenerationRecord.Kind) -> Job? { jobs.last { $0.kind == kind && !$0.state.isActive && $0.origin.isWorkspace } }

    // MARK: Commands

    @discardableResult
    func enqueue(_ request: ImageGenerationRequest, model: RunnableModel, estimatedBytes: UInt64, target: RunTarget = .local) -> Job {
        enqueue(.image(request), model: model, estimatedBytes: estimatedBytes, target: target)
    }

    @discardableResult
    func enqueue(_ payload: GenerationPayload, model: RunnableModel, estimatedBytes: UInt64, target: RunTarget = .local,
                 cloud: CloudRunOptions? = nil, origin: Origin = .workspace, destination: Destination = .gallery,
                 outputDirectory: URL? = nil, onFinish: ((Job) -> Void)? = nil) -> Job {
        let job = Job(payload: payload, model: model, target: cloud == nil ? target : .cloud, estimatedBytes: estimatedBytes, cloud: cloud,
                      origin: origin, destination: destination)
        job.outputDirectory = outputDirectory
        job.onFinish = onFinish
        // A confirmed cloud job holds its estimate against the spending limits until it ends.
        if let cloud { cloudBackend?.reserve(job.id, options: cloud) }
        jobs.append(job)
        idleUnload?.cancel()
        startIfNeeded()
        return job
    }

    func cancel(_ job: Job) {
        switch job.state {
        case .queued:
            job.state = .cancelled
            cloudBackend?.releaseReservation(job.id)
            jobs.removeAll { $0.id == job.id }
            finish(job)
        case .startingEngine, .loadingModel, .generating:
            job.cancelRequested = true
            if job.target == .cloud { cloudBackend?.cancel() } else { backend.cancel() }
        default:
            break
        }
    }

    /// Queues the same job again (after a failure).
    @discardableResult
    func retry(_ job: Job) -> Job {
        jobs.removeAll { $0.id == job.id }
        return enqueue(job.payload, model: job.model, estimatedBytes: job.estimatedBytes, target: job.target, cloud: job.cloud,
                       origin: job.origin, destination: job.destination, outputDirectory: job.outputDirectory, onFinish: job.onFinish)
    }

    /// Frees the loaded model's memory, then queues the job again.
    func freeMemoryAndRetry(_ job: Job) async {
        await backend.unload()
        retry(job)
    }

    func cancelAll() {
        pending.forEach(cancel)
        if let current { cancel(current) }
    }

    /// Removes finished jobs from the list (records stay in the Gallery).
    /// A finished output whose Gallery save failed: report it, keep the files, allow a retry.
    private func keepUnsaved(_ record: GenerationRecord, for job: Job, error: Error) {
        let noun = switch job.kind { case .image: "picture"; case .video: "video"; case .audio: "audio" }
        let message = "Your \(noun) was made, but it couldn\u{2019}t be added to the Gallery (\(error.localizedDescription)). "
            + "The file\(record.filePaths.count == 1 ? " is" : "s are") safe on disk."
        job.phase = nil
        job.preview = nil
        job.unsavedRecord = record
        job.failure = .failed(message)
        job.state = .failed(message)
    }

    /// Tries the Gallery save again for an output that was made but not saved.
    func saveAgain(_ job: Job) {
        guard let record = job.unsavedRecord else { return }
        do {
            try gallery.add(record)
            job.unsavedRecord = nil
            job.failure = nil
            job.recordID = record.id
            job.state = .completed
        } catch {
            keepUnsaved(record, for: job, error: error)
        }
    }

    /// Drops one finished job from the list (a workflow has taken its result).
    func forget(_ job: Job) {
        guard !job.state.isActive else { return }
        jobs.removeAll { $0.id == job.id }
    }

    func clearFinished() {
        jobs.removeAll { !$0.state.isActive }
    }

    // MARK: Holding the engine (Phase 5)

    /// Waits until the engine is free, then holds it for the run. Throws `GenerationError.busy`
    /// when training has the GPU, and `.cancelled` when `releaseEngine` is called while waiting.
    func acquireEngine(runID: UUID, name: String) async throws {
        if activeHold?.runID == runID { return }
        let hold = EngineHold(runID: runID, name: name)
        idleUnload?.cancel()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            hold.continuation = continuation
            waitingHolds.append(hold)
            startIfNeeded()
        }
    }

    /// Lets go of the engine (or stops waiting for it). Safe to call more than once.
    func releaseEngine(runID: UUID) {
        if let index = waitingHolds.firstIndex(where: { $0.runID == runID }) {
            let hold = waitingHolds.remove(at: index)
            hold.continuation?.resume(throwing: GenerationError.cancelled)
            hold.continuation = nil
        }
        if activeHold?.runID == runID {
            activeHold = nil
            wake()
        }
    }

    private func wake() {
        let waiter = waiter
        self.waiter = nil
        waiter?.resume()
    }

    // MARK: Running

    private func startIfNeeded() {
        guard runner == nil else { wake(); return }
        runner = Task { [weak self] in
            while let self {
                if let hold = self.activeHold {
                    // The engine belongs to that run: only its own jobs (coarse nodes) run.
                    if let job = self.jobs.first(where: { $0.state == .queued && $0.origin.runID == hold.runID }) {
                        await self.run(job)
                        self.finish(job)
                    } else {
                        await withCheckedContinuation { self.waiter = $0 }
                    }
                    continue
                }
                let job = self.jobs.first(where: { $0.state == .queued })
                if let hold = self.waitingHolds.first, job == nil || hold.createdAt <= job!.createdAt {
                    self.waitingHolds.removeFirst()
                    if let reason = self.blockedReason() {
                        hold.continuation?.resume(throwing: GenerationError.busy(reason))
                    } else {
                        self.activeHold = hold
                        hold.continuation?.resume()
                    }
                    hold.continuation = nil
                    continue
                }
                guard let job else { break }
                await self.run(job)
                self.finish(job)
            }
            self?.runner = nil
            self?.scheduleIdleUnload()
        }
    }

    /// Tells a `.caller` job's owner that it ended (once).
    private func finish(_ job: Job) {
        let callback = job.onFinish
        job.onFinish = nil
        callback?(job)
    }

    private func run(_ job: Job) async {
        let engine: any InferenceBackend
        if job.target == .cloud {
            guard let cloudBackend, let options = job.cloud else {
                job.failure = .failed("Turn on Cloud GPUs in Settings to run this job.")
                job.state = .failed(job.failure!.localizedDescription)
                return
            }
            cloudBackend.options = options
            cloudBackend.reservationID = job.id
            engine = cloudBackend
        } else {
            engine = backend
        }
        if job.target == .local, let reason = blockedReason() {
            job.failure = .busy(reason)
            job.state = .failed(reason)
            return
        }
        defer { if job.target == .cloud { cloudBackend?.releaseReservation(job.id) } }
        job.state = .startingEngine
        onModelUsed(job.model.id)
        let onEvent: @MainActor (GenerationEvent) -> Void = { [weak job] event in
            guard let job else { return }
            job.onEvent?(event)
            switch event {
            case .startingEngine: job.state = .startingEngine
            case .loadingModel: job.state = .loadingModel
            case .progress(let step, let total, let preview):
                if step > 0 { job.statusText = nil }
                if job.state != .generating || step == 0 { job.stepStartedAt = .now }
                job.state = .generating
                job.step = step
                job.totalSteps = total
                if let preview, let image = NSImage(data: preview) { job.preview = image }
            case .phase(let phase):
                job.phase = phase
            case .memory(let current, let peak):
                job.memoryCurrent = current
                job.memoryPeak = peak
            case .status(let text):
                job.statusText = text
            }
        }
        do {
            let record: GenerationRecord
            let peak: UInt64
            switch job.payload {
            case .image(let request):
                let result = try await engine.generateImage(request, model: job.model, outputDirectory: job.outputDirectory ?? outputDirectory(), onEvent: onEvent)
                record = GenerationRecord(model: job.model, request: request, result: result,
                                          estimatedMemoryBytes: job.estimatedBytes, target: job.target)
                peak = result.peakMemoryBytes
            case .audio(let request):
                let result = try await engine.generateAudio(request, model: job.model, outputDirectory: job.outputDirectory ?? outputDirectory(), onEvent: onEvent)
                record = GenerationRecord(model: job.model, audio: request, result: result,
                                          estimatedMemoryBytes: job.estimatedBytes, target: job.target)
                peak = result.peakMemoryBytes
            case .video(let request):
                let result = try await engine.generateVideo(request, model: job.model, outputDirectory: job.outputDirectory ?? outputDirectory(), onEvent: onEvent)
                record = GenerationRecord(model: job.model, video: request, result: result,
                                          estimatedMemoryBytes: job.estimatedBytes, target: job.target)
                peak = result.peakMemoryBytes
            }
            // Cancelled, but the engine finished anyway (a late success): honour the cancel.
            // The output files are left where the engine wrote them; they're just not
            // recorded in the Gallery.
            if job.cancelRequested { throw GenerationError.cancelled }
            if job.target == .cloud, let cost = cloudBackend?.lastCostUSD {
                record.cloudCostCents = Int((cost * 100).rounded())
            }
            switch job.destination {
            case .caller:
                job.result = record
            case .gallery:
                do {
                    try gallery.add(record)
                } catch {
                    keepUnsaved(record, for: job, error: error)
                    return
                }
                job.recordID = record.id
            }
            job.phase = nil
            job.preview = nil
            job.state = .completed
            if settings.recordMemoryCalibration, job.target == .local {
                let image = job.imageRequest, audio = job.audioRequest, video = job.videoRequest
                CalibrationLog.append(.init(
                    date: .now, architecture: job.model.architecture.rawValue, modelName: job.model.name,
                    width: image?.width ?? video?.width ?? 0, height: image?.height ?? video?.height ?? 0,
                    batchSize: image?.batchSize ?? audio?.count ?? video?.count ?? 1,
                    steps: image?.steps ?? audio?.steps ?? video?.steps ?? 0, estimatedBytes: job.estimatedBytes,
                    measuredPeakBytes: peak, chip: chipName, durationSeconds: audio?.durationSeconds,
                    frames: video?.frames), to: calibrationURL)
            }
        } catch let error as GenerationError where error == .cancelled {
            job.phase = nil
            job.state = .cancelled
            job.preview = nil
        } catch let error as GenerationError {
            job.phase = nil
            job.failure = error
            job.state = .failed(error.localizedDescription)
            job.preview = nil
        } catch {
            job.phase = nil
            job.failure = .failed(error.localizedDescription)
            job.state = .failed(error.localizedDescription)
            job.preview = nil
        }
    }

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        guard settings.autoUnloadMinutes > 0 else { return }
        let delay = idleUnloadDelayOverride ?? .seconds(settings.autoUnloadMinutes * 60)
        idleUnload = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.runner == nil else { return }
            await self.backend.unload()
        }
    }
}
