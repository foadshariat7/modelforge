import Foundation
import Observation
import SwiftData

/// Runs LoRA training (Optional Module A) and keeps its history.
///
/// - Training runs in its **own engine process** (the same worker script and
///   environment as generation), so stopping it returns every byte of memory,
///   and a crash can't take generation down with it.
/// - Before starting, the generation engine's model is unloaded and new
///   generations wait with a clear message: both on one GPU would fight for memory.
/// - Progress, losses and samples are saved with the run. The trainer writes a
///   checkpoint every `saveEvery` steps and on pause, so quitting, a crash or a
///   power cut loses at most that much work; such runs reopen as Paused.
/// - The finished LoRA is copied (APFS clone) into model storage and added to
///   the Library, tagged with its base model and trigger word.
@MainActor
@Observable
final class TrainingService {
    struct Live: Equatable {
        var runID: UUID
        var phase: String = "starting"
        var step = 0
        var total = 0
        var loss: Float?
        var secondsPerStep: Double?
        var memoryCurrent: UInt64 = 0
        var memoryPeak: UInt64 = 0
        var startedAt = Date()
        var trainableParameters: Int?
        /// Running on a rented GPU (doesn't use this Mac's GPU).
        var inCloud = false

        var secondsRemaining: Double? {
            guard phase == "training", let secondsPerStep, total > step else { return nil }
            return secondsPerStep * Double(total - step)
        }

        var phaseTitle: String {
            switch phase {
            case "starting": return "Starting the engine"
            case "loading": return "Loading the base model"
            case "caching": return "Reading your pictures and captions"
            case "training": return "Training"
            case "sampling": return "Making sample pictures"
            case "saving": return "Saving"
            default: return phase
            }
        }
    }

    enum TrainingError: LocalizedError {
        case engineNotInstalled
        case busy(String)
        case baseModelMissing(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .engineNotInstalled: return "The engine isn\u{2019}t set up yet. Set it up in Settings \u{2192} Engines."
            case .busy(let message): return message
            case .baseModelMissing(let name): return "The base model \u{201C}\(name)\u{201D} is no longer in the Library. Download it again to continue this run."
            case .unsupported(let message): return message
            }
        }
    }

    /// Families the trainer supports (mf_training_backend.py).
    nonisolated static let supportedArchitectures: Set<ModelArchitecture> = [.sd15, .sdxl, .flux1]
    /// The family to train as, checked against the model's own files: Library records made before
    /// SD 2 detection existed can say SD 1.5 for SD 2 models (e.g. sd-turbo). SD 1.x's text encoder
    /// is 768 wide, SD 2's OpenCLIP 1024.
    nonisolated static func effectiveArchitecture(of model: RunnableModel) -> ModelArchitecture {
        guard model.architecture == .sd15,
              let data = try? Data(contentsOf: model.folder.appendingPathComponent("text_encoder/config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let width = config["hidden_size"] as? Int else { return model.architecture }
        return width == 1024 ? .sd2 : model.architecture
    }

    /// Library tag on LoRAs trained here.
    nonisolated static let trainedTag = "modelforge:trained"

    private(set) var runs: [TrainingRun] = []
    private(set) var live: Live?
    /// Set while captions are being written: (done, total).
    private(set) var captioning: (done: Int, total: Int)?
    let power = PowerGuard()
    let captioner: CaptionerModel

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let runtime: PythonRuntime
    @ObservationIgnored private let library: ModelLibrary
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let configs: SingleFileConfigs
    @ObservationIgnored private var client: PythonWorkerClient?
    @ObservationIgnored private var requestID: Int?
    /// The engine running the active run: the local worker or a rented GPU.
    @ObservationIgnored private var connection: EngineConnection?
    /// Cloud module, for training on rented GPUs.
    @ObservationIgnored var cloud: CloudService?
    /// The active run's losses, updated every step (the run itself is saved every few seconds).
    private(set) var lossBuffer: [Float] = []
    @ObservationIgnored private var lastSave = Date.distantPast
    /// Whether generation is running (training waits) and a way to free its memory.
    @ObservationIgnored var generationIsBusy: () -> Bool = { false }
    @ObservationIgnored var freeGenerationMemory: () async -> Void = {}
    /// Where runs keep their files: `~/Library/Application Support/ModelForge/Training`.
    @ObservationIgnored let root: URL

    init(context: ModelContext, runtime: PythonRuntime, library: ModelLibrary, settings: AppSettings,
         configs: SingleFileConfigs, root: URL = TrainingService.defaultRoot) {
        self.context = context
        self.runtime = runtime
        self.library = library
        self.settings = settings
        self.configs = configs
        self.root = root
        self.captioner = CaptionerModel(runtimeRoot: runtime.layout.root)
        reload()
        recoverInterruptedRuns()
    }

    nonisolated static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Training", isDirectory: true)
    }

    var isBusy: Bool { live != nil || captioning != nil }

    func reload() {
        let descriptor = FetchDescriptor<TrainingRun>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        runs = (try? context.fetch(descriptor)) ?? []
    }

    func run(id: UUID) -> TrainingRun? { runs.first { $0.id == id } }

    /// Losses to chart: live while training, saved otherwise.
    func losses(of run: TrainingRun) -> [Float] { live?.runID == run.id ? lossBuffer : run.losses }

    /// Runs left "training" by a quit or crash: resumable if a checkpoint was saved.
    private func recoverInterruptedRuns() {
        for run in runs where run.status.isActive {
            if run.hasCheckpoint {
                run.status = .paused
                run.errorMessage = "ModelForge quit while training. Resume continues from the last checkpoint."
                run.step = checkpointStep(run) ?? run.step
            } else {
                run.status = .failed
                run.errorMessage = "ModelForge quit before the first checkpoint was saved. Start the run again."
            }
        }
        try? context.save()
    }

    private func checkpointStep(_ run: TrainingRun) -> Int? {
        guard let data = try? Data(contentsOf: run.folder.appendingPathComponent("checkpoint/state.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["step"] as? Int
    }

    // MARK: Creating runs

    /// Prepares the pictures (converted and resized into the run's folder) and saves a new run.
    func createRun(config: TrainingConfig, base: RunnableModel, candidates: [TrainingDataset.Candidate],
                   estimatedBytes: UInt64) async throws -> TrainingRun {
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let resolution = config.memory.resolution
        let items = try await Task.detached(priority: .userInitiated) {
            try TrainingDataset.prepare(candidates, resolution: resolution, into: folder)
        }.value
        let run = TrainingRun(id: id, config: config, baseModelID: base.id, baseModelName: base.name,
                              architecture: base.architecture, items: items, folder: folder, estimatedBytes: estimatedBytes)
        context.insert(run)
        try context.save()
        reload()
        return run
    }

    /// A new draft with the same settings and pictures (to train again with changes).
    func duplicate(_ run: TrainingRun) throws -> TrainingRun {
        guard var config = run.config else { throw TrainingError.unsupported("This run\u{2019}s settings couldn\u{2019}t be read.") }
        config.name += " 2"
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: run.folder.appendingPathComponent("dataset"), to: folder.appendingPathComponent("dataset"))
        let copy = TrainingRun(id: id, config: config, baseModelID: run.baseModelID, baseModelName: run.baseModelName,
                               architecture: run.architecture, items: run.items, folder: folder,
                               estimatedBytes: UInt64(max(0, run.estimatedBytes)))
        context.insert(copy)
        try context.save()
        reload()
        return copy
    }

    /// Saves edits to a run that hasn't started.
    func update(_ run: TrainingRun, config: TrainingConfig, items: [TrainingItem]? = nil) {
        run.config = config
        run.totalSteps = config.steps
        if let items { run.items = items }
        run.updatedAt = .now
        try? context.save()
    }

    /// Moves the run's folder (pictures, samples, checkpoints) to the Trash. A LoRA it
    /// added to the Library stays there.
    func delete(_ run: TrainingRun) throws {
        guard live?.runID != run.id else { throw TrainingError.busy("Stop the run before deleting it.") }
        if FileManager.default.fileExists(atPath: run.folder.path) {
            try FileManager.default.trashItem(at: run.folder, resultingItemURL: nil)
        }
        context.delete(run)
        try context.save()
        reload()
    }

    // MARK: Running

    /// Starts (or resumes) a run in the background; a reason it can't start is shown on the run.
    func launch(_ run: TrainingRun) {
        Task {
            do {
                try await start(run)
            } catch {
                run.errorMessage = error.localizedDescription
                try? context.save()
            }
        }
    }

    /// Starts a run, or resumes it from its checkpoint.
    func start(_ run: TrainingRun) async throws {
        guard live == nil else { throw TrainingError.busy("Another run is training. Pause or stop it first.") }
        guard captioning == nil else { throw TrainingError.busy("Wait for captioning to finish.") }
        guard let config = run.config else { throw TrainingError.unsupported("This run\u{2019}s settings couldn\u{2019}t be read.") }
        let gpu = config.cloudGPU
        if gpu == nil {
            guard runtime.status(of: .diffusers).isReady else { throw TrainingError.engineNotInstalled }
            guard !generationIsBusy() else {
                throw TrainingError.busy("A generation is running. Training starts once it finishes or you cancel it.")
            }
        }
        guard Self.supportedArchitectures.contains(run.architecture),
              let checked = library.model(id: run.baseModelID).flatMap(RunnableModel.init),
              Self.supportedArchitectures.contains(Self.effectiveArchitecture(of: checked)) else {
            throw TrainingError.unsupported("LoRA training supports SD 1.5, SDXL and FLUX.1 base models.")
        }
        guard let installed = library.model(id: run.baseModelID), let base = RunnableModel(installed) else {
            throw TrainingError.baseModelMissing(run.baseModelName)
        }
        let resume = run.hasCheckpoint && run.step > 0 && run.status != .completed

        live = Live(runID: run.id, total: config.steps, startedAt: .now, inCloud: gpu != nil)
        run.status = .preparing
        run.errorMessage = nil
        lossBuffer = resume ? Array(run.losses.prefix(run.step)) : []
        if !resume {
            run.samples = []
            run.step = 0
        }
        try? context.save()
        if gpu == nil { power.begin(reason: "ModelForge is training \u{201C}\(config.name)\u{201D}") }
        defer {
            power.end()
            live = nil
            requestID = nil
            connection = nil
            client?.stop()
            client = nil
            try? context.save()
        }

        do {
            if let gpu {
                let started = Date()
                let previousSeconds = run.trainingSeconds
                let result = try await runInCloud(run, config: config, base: base, resume: resume, gpu: gpu)
                run.trainingSeconds = previousSeconds + Date().timeIntervalSince(started)
                try finish(run, config: config, result: result)
                return
            }
            await freeGenerationMemory()
            let params = try await parameters(run: run, config: config, base: base, resume: resume)
            let client = try await startWorker(log: "training.log")
            let sampler = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    if let footprint = client.memoryFootprint(), let self, var live = self.live {
                        live.memoryCurrent = footprint
                        live.memoryPeak = max(live.memoryPeak, footprint)
                        self.live = live
                        run.peakMemoryBytes = max(run.peakMemoryBytes, Int64(footprint))
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            defer { sampler.cancel() }
            let local = LocalEngineConnection(client: client)
            connection = local
            let started = Date()
            let previousSeconds = run.trainingSeconds
            let runID = run.id
            let result = try await local.run("train_lora", params) { [weak self] method, params in
                guard method == "progress" else { return }
                let service = self
                Task { @MainActor in
                    guard let service, let run = service.run(id: runID) else { return }
                    service.handleProgress(params, run: run)
                }
            }
            run.trainingSeconds = previousSeconds + Date().timeIntervalSince(started)
            try finish(run, config: config, result: result)
        } catch let error as WorkerError {
            run.losses = lossBuffer
            switch error {
            case .remote(code: "cancelled", _):
                run.status = .cancelled
            case .remote(code: "out_of_memory", _) where gpu != nil:
                run.status = .failed
                run.errorMessage = "The cloud GPU ran out of memory. Choose a GPU with more memory, or lower the resolution or batch size."
            case .remote(code: "out_of_memory", _), .exited(status: 9, _), .exited(status: 137, _):
                run.status = .failed
                run.errorMessage = "Your Mac ran out of memory while training. Try a lower resolution, batch size 1, gradient checkpointing on, or a smaller LoRA rank, and close other apps."
                    + (run.hasCheckpoint ? " Resume continues from the last checkpoint." : "")
            case .remote(_, let message):
                run.status = .failed
                run.errorMessage = message
            default:
                run.status = .failed
                run.errorMessage = error.localizedDescription + (run.hasCheckpoint ? " Resume continues from the last checkpoint." : "")
            }
            run.step = checkpointStep(run).map { min($0, run.step) } ?? run.step
        } catch {
            run.losses = lossBuffer
            run.status = .failed
            run.errorMessage = error.localizedDescription
        }
    }

    /// Pause (checkpoint, resumable), stop (checkpoint + save the LoRA as it is) or cancel (discard).
    func control(_ action: String) {
        guard let connection else { return }
        if var live { live.phase = action == "cancel" ? "cancelling" : "saving"; self.live = live }
        connection.control(action)
    }

    private func setPhase(_ text: String) {
        guard var live else { return }
        live.phase = text
        self.live = live
    }

    // MARK: Cloud training

    /// Runs `train_lora` on a rented GPU: the base model is fetched there from Hugging Face, the
    /// prepared pictures (and the checkpoint, when resuming) are uploaded, progress and samples
    /// stream back, and the LoRA and checkpoint come home. The instance then idles down as usual.
    private func runInCloud(_ run: TrainingRun, config: TrainingConfig, base: RunnableModel, resume: Bool, gpu: CloudGPU) async throws -> JSONValue {
        guard let cloud else { throw TrainingError.unsupported("Turn on Cloud GPUs in Settings to train in the cloud.") }
        guard let installed = library.model(id: base.id), let descriptor = installed.descriptor, descriptor.source == .huggingFace else {
            throw TrainingError.unsupported("Cloud training needs a base model downloaded from Hugging Face (the instance downloads it there).")
        }
        let job = cloud.record(CloudJob(provider: .runpod, kind: .training, modelName: config.name,
                                        remoteModel: "\(descriptor.sourceID) on \(gpu.name)", estimatedUSD: config.cloudEstimateUSD ?? 0,
                                        uploadSummary: "\(run.items.count) training pictures and their captions"))
        job.resultID = run.id
        var instance: CloudService.ActiveInstance?
        var limitHit = false
        defer {
            if instance != nil { cloud.jobFinished() }
            cloud.save()
        }
        do {
            job.status = .startingInstance
            setPhase("Starting a cloud GPU")
            let ready = try await cloud.ensureInstance(gpu: gpu) { [weak self] text in self?.setPhase(text) }
            instance = ready
            job.instanceID = ready.record.id
            let client = ready.client
            client.onStatus = { [weak self] text in Task { @MainActor in self?.setPhase(text) } }
            connection = client

            job.status = .uploading
            setPhase("Downloading \(base.name) on the instance")
            let files = DownloadPlanner.files(for: base.variant, in: descriptor).map(\.path)
            let modelPath = try await client.downloadModel(repo: descriptor.sourceID, revision: descriptor.revision, files: files)
            let prefix = "runs/\(run.id.uuidString)"
            let runDir = "\(ready.workspace)/inputs/\(prefix)"
            setPhase("Uploading \(run.items.count) pictures")
            var dataset: [JSONValue] = []
            for item in run.items {
                let remote = try await client.upload(run.folder.appendingPathComponent(item.preparedPath), as: "\(prefix)/\(item.preparedPath)")
                dataset.append(["image": .string(remote), "caption": .string(item.caption)])
            }
            if resume {
                for name in Self.checkpointFiles {
                    _ = try await client.upload(run.folder.appendingPathComponent("checkpoint/\(name)"), as: "\(prefix)/checkpoint/\(name)")
                }
            }
            guard case .object(var params) = try await parameters(run: run, config: config, base: base, resume: resume),
                  case .object(var baseParams)? = params["base"] else { throw TrainingError.unsupported("Couldn\u{2019}t prepare the run.") }
            baseParams["path"] = .string(modelPath)
            if baseParams["config_dir"] != nil, let family = SingleFileConfigs.family(for: base.architecture) {
                baseParams["config_dir"] = .string(try await cloud.uploadConfigs(family, from: configs, to: ready))
            }
            params["base"] = .object(baseParams)
            params["dataset"] = .array(dataset)
            params["run_dir"] = .string(runDir)

            job.status = .running
            cloud.save()
            // At the per-job limit, stop and keep what was learned (rather than discard it).
            let perSecond = ready.record.costPerHour / 3600
            let allowed = perSecond > 0 ? cloud.jobLimitUSD / perSecond : .infinity
            let started = Date()
            let watchdog = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if Date().timeIntervalSince(started) > allowed { limitHit = true; client.control("stop"); return }
                }
            }
            defer { watchdog.cancel() }
            let runID = run.id
            let localFolder = run.folder
            var result = try await client.run("train_lora", .object(params)) { [weak self] method, params in
                guard method == "progress" else { return }
                let service = self
                Task { @MainActor in
                    var params = params
                    if let samples = params["samples"]?.array?.compactMap(\.string), case .object(var fields) = params {
                        var local: [JSONValue] = []
                        for path in samples {
                            let destination = localFolder.appendingPathComponent("samples/\(URL(fileURLWithPath: path).lastPathComponent)")
                            if (try? await client.download(path, to: destination)) != nil { local.append(.string(destination.path)) }
                        }
                        fields["samples"] = .array(local)
                        params = .object(fields)
                    }
                    guard let service, let run = service.run(id: runID) else { return }
                    service.handleProgress(params, run: run)
                }
            }
            job.status = .downloading
            setPhase("Downloading the LoRA")
            for name in Self.checkpointFiles {
                try? await client.download("\(runDir)/checkpoint/\(name)", to: run.folder.appendingPathComponent("checkpoint/\(name)"))
            }
            if let remote = result["lora_file"]?.string, case .object(var fields) = result {
                let local = run.folder.appendingPathComponent(URL(fileURLWithPath: remote).lastPathComponent)
                try await client.download(remote, to: local)
                fields["lora_file"] = .string(local.path)
                result = .object(fields)
            }
            job.status = .completed
            if limitHit { run.errorMessage = "Stopped at your \(SpendLimits.usd(cloud.jobLimitUSD)) per-job limit; the LoRA was saved as it was." }
            return result
        } catch {
            job.status = (error as? WorkerError)?.code == "cancelled" ? .cancelled : .failed
            job.errorMessage = job.status == .cancelled ? nil : error.localizedDescription
            throw error
        }
    }

    nonisolated static let checkpointFiles = ["lora.safetensors", "optimizer.pt", "state.json"]

    func pause() { control("pause") }
    func stopAndSave() { control("stop") }
    func cancel() { control("cancel") }

    private func handleProgress(_ params: JSONValue, run: TrainingRun) {
        guard var live, live.runID == run.id else { return }
        if let phase = params["phase"]?.string { live.phase = phase }
        if let total = params["total"]?.int { live.total = total }
        if let step = params["step"]?.int {
            if live.phase == "training", step < lossBuffer.count { lossBuffer = Array(lossBuffer.prefix(step)) } // resumed
            live.step = step
            run.step = step
        }
        if run.status == .preparing, live.phase == "training" { run.status = .running }
        if let loss = params["loss"]?.double {
            live.loss = Float(loss)
            lossBuffer.append(Float(loss))
        }
        if let rate = params["seconds_per_step"]?.double { live.secondsPerStep = rate }
        if let trainable = params["trainable"]?.int { live.trainableParameters = trainable }
        if let samples = params["samples"]?.array {
            let step = params["step"]?.int ?? live.step
            var list = run.samples.filter { $0.step != step }
            list += samples.compactMap { $0.string }.map { TrainingSample(step: step, path: relativePath($0, in: run.folder)) }
            run.samples = list.sorted { ($0.step, $0.path) < ($1.step, $1.path) }
        }
        self.live = live
        // Persist progress every few seconds, not every step.
        if Date().timeIntervalSince(lastSave) > 5 || params["checkpoint"] != nil {
            run.losses = lossBuffer
            run.updatedAt = .now
            try? context.save()
            lastSave = .now
        }
    }

    private func finish(_ run: TrainingRun, config: TrainingConfig, result: JSONValue) throws {
        run.losses = lossBuffer
        run.step = result["step"]?.int ?? run.step
        if let peak = result["peak_mps_bytes"]?.double { run.peakMemoryBytes = max(run.peakMemoryBytes, Int64(peak)) }
        switch result["status"]?.string {
        case "paused":
            run.status = .paused
        case "stopped", "completed":
            run.status = result["status"]?.string == "completed" ? .completed : .stopped
            if let path = result["lora_file"]?.string {
                let model = try installLoRA(from: URL(fileURLWithPath: path), run: run, config: config)
                run.loraModelID = model.id
            }
        default:
            run.status = .failed
            run.errorMessage = "The engine returned an unexpected result."
        }
    }

    private func relativePath(_ path: String, in folder: URL) -> String {
        let prefix = folder.standardizedFileURL.path + "/"
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized.hasPrefix(prefix) ? String(standardized.dropFirst(prefix.count)) : path
    }

    // MARK: Engine

    private func startWorker(log: String) async throws -> PythonWorkerClient {
        let client = PythonWorkerClient(python: runtime.layout.python(.diffusers), script: runtime.workerScript,
                                        environment: runtime.environment(),
                                        logURL: runtime.layout.logs.appendingPathComponent(log))
        try await client.start()
        self.client = client
        return client
    }

    func parameters(run: TrainingRun, config: TrainingConfig, base: RunnableModel, resume: Bool) async throws -> JSONValue {
        var baseParams: [String: JSONValue] = ["path": .string(base.folder.path)]
        if let file = PyTorchBackend.singleFile(of: base) {
            guard let family = SingleFileConfigs.family(for: base.architecture) else {
                throw TrainingError.unsupported("Single-file \(base.architecture.title) checkpoints can\u{2019}t be trained yet; use the full (diffusers) version.")
            }
            do {
                baseParams["config_dir"] = .string(try await configs.ensure(family).path)
            } catch {
                throw TrainingError.unsupported("The first time a single-file \(base.architecture.title) model is used, ModelForge downloads its configuration (about 3 MB). Connect to the internet and try again.")
            }
            baseParams["single_file"] = .string(file.path)
        } else if base.variant.files.contains(where: { $0.fileName.contains(".fp16.") }) {
            baseParams["variant"] = "fp16"
        }
        let memory = config.memory
        let settings: [String: JSONValue] = [
            "rank": .number(Double(memory.loraRank)),
            "alpha": .number(Double(config.alpha)),
            "learning_rate": .number(config.learningRate),
            "steps": .number(Double(config.steps)),
            "batch_size": .number(Double(memory.batchSize)),
            "resolution": .number(Double(memory.resolution)),
            "gradient_checkpointing": .bool(memory.gradientCheckpointing),
            "precision": .string(memory.basePrecision == .full ? "float32" : "bfloat16"),
            "optimizer": .string(memory.optimizer == .sgd ? "sgd" : "adamw"),
            "save_every": .number(Double(config.saveEvery)),
            "sample_every": .number(Double(config.sampleEvery)),
            "sample_prompts": .array(config.samplePrompts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { .string($0) }),
            "flip": .bool(config.flip),
            "seed": .number(Double(config.seed)),
        ]
        return [
            "architecture": .string(run.architecture.rawValue),
            "base_name": .string(base.name),
            "base": .object(baseParams),
            "dataset": .array(run.items.map {
                ["image": .string(run.folder.appendingPathComponent($0.preparedPath).path), "caption": .string($0.caption)]
            }),
            "trigger": .string(config.trigger),
            "run_dir": .string(run.folder.path),
            "output_name": .string(config.fileStem),
            "resume": .bool(resume),
            "settings": .object(settings),
        ]
    }

    // MARK: Captions

    /// Describes each picture with the local captioner (downloaded on first use).
    func caption(_ images: [URL]) async throws -> [String] {
        guard live == nil else { throw TrainingError.busy("Captioning waits while a run is training.") }
        guard runtime.status(of: .diffusers).isReady else { throw TrainingError.engineNotInstalled }
        guard captioner.isComplete else { throw TrainingError.unsupported("Download the captioning model first.") }
        captioning = (0, images.count)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ModelForge-captions-\(UUID().uuidString)")
        defer {
            captioning = nil
            requestID = nil
            client?.stop()
            client = nil
            try? FileManager.default.removeItem(at: scratch)
        }
        // PNG copies: the engine reads PNG/JPEG, and HEIC is common on Macs.
        let prepared = try await Task.detached(priority: .userInitiated) { () -> [String] in
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            return try images.enumerated().map { index, url in
                let destination = scratch.appendingPathComponent("\(index).png")
                try TrainingDataset.writeResized(url, shortSide: 512, to: destination)
                return destination.path
            }
        }.value
        let client = try await startWorker(log: "captions.log")
        requestID = client.upcomingRequestID
        let total = images.count
        let result = try await client.call("caption_images", [
            "model_path": .string(captioner.folder.path),
            "images": .array(prepared.map { .string($0) }),
        ]) { [weak self] method, params in
            guard method == "progress", let done = params["step"]?.int else { return }
            let service = self
            Task { @MainActor in service?.captioning = (done, total) }
        }
        return (result["captions"]?.array ?? []).map { $0.string ?? "" }
    }

    func cancelCaptioning() {
        guard captioning != nil, let client, let requestID else { return }
        client.cancel(requestID: requestID)
    }

    // MARK: Results

    /// Copies the LoRA into model storage and adds it to the Library.
    @discardableResult
    func installLoRA(from file: URL, run: TrainingRun, config: TrainingConfig) throws -> InstalledModel {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let descriptor = Self.descriptor(for: run, config: config, fileName: file.lastPathComponent, size: size)
        let variant = Self.variant(config: config, fileName: file.lastPathComponent, size: size, steps: run.step)
        let destination = settings.storageDirectory
            .appendingPathComponent("trained/\(config.fileStem)-\(run.id.uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let target = destination.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.copyItem(at: file, to: target) // a clone on APFS
        let request = DownloadRequest(id: UUID(), descriptor: descriptor, variant: variant, architecture: run.architecture,
                                      files: variant.files, destination: destination, createdAt: .now, replacesInstalledID: nil)
        return try library.install(request, diskBytes: Int64(size))
    }

    nonisolated static func descriptor(for run: TrainingRun, config: TrainingConfig, fileName: String, size: UInt64) -> ModelDescriptor {
        let trigger = config.trigger.trimmingCharacters(in: .whitespaces)
        return ModelDescriptor(
            source: .local, sourceID: "trained-\(run.id.uuidString.lowercased())", name: config.name, author: "You",
            task: .textToImage, architecture: run.architecture, libraryName: "diffusers",
            tags: [trainedTag, "lora", "base:\(run.baseModelName)"], downloads: nil, likes: nil, lastModified: .now,
            gated: .open, license: LicenseInfo(identifier: "modelforge-trained", url: nil),
            revision: "\(run.id.uuidString.prefix(8))-\(run.step)", webURL: nil,
            files: [ModelFile(path: fileName, sizeBytes: size)],
            triggerWords: trigger.isEmpty ? nil : [trigger])
    }

    nonisolated static func variant(config: TrainingConfig, fileName: String, size: UInt64, steps: Int) -> WeightsVariant {
        WeightsVariant(
            id: "lora", label: "LoRA rank \(config.memory.loraRank) \u{00B7} \(steps) steps",
            files: [ModelFile(path: fileName, sizeBytes: size)],
            components: [ComponentWeights(name: "lora", role: .other, parameterCount: size / 2, storedBytes: size,
                                          bytesByDType: ["F16": size], confidence: .exact)],
            notes: [], isLoRA: true)
    }

    /// The trained LoRA file of a finished run, if it's still in the Library.
    func loraFile(of run: TrainingRun) -> URL? {
        guard let id = run.loraModelID, let model = library.model(id: id), let runnable = RunnableModel(model) else { return nil }
        return runnable.loraFile
    }
}
