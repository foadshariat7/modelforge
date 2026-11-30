import Foundation

/// What the user confirmed for a cloud job: where it runs and what it was estimated to cost.
nonisolated struct CloudRunOptions: Equatable, Sendable {
    var provider: CloudProviderKind
    /// Hosted providers.
    var hostedModelID: String?
    /// Rented GPUs.
    var gpu: CloudGPU?
    var estimate: CloudCostEstimate
    var uploadSummary: String
}

/// Runs queued generations in the cloud through the same `InferenceBackend` interface
/// as local engines, so the queue, progress, Gallery and history treat them alike.
///
/// - Hosted (fal, Replicate): submit, poll (retrying through network drops), download
///   the outputs. The cost is the provider's price for what was produced.
/// - Rented GPU (RunPod): ModelForge's own worker on the instance. The model is fetched
///   there from Hugging Face; LoRAs, start pictures and single-file configs are uploaded;
///   outputs come back through the same result handling as local runs. A job is
///   stopped if it reaches the per-job spending limit.
@MainActor
final class CloudBackend: InferenceBackend {
    let kind: InferenceBackendKind = .cloud
    /// Set by the queue for each job before calling generate.
    var options: CloudRunOptions?
    /// The queue's job id: the key of the job's spend reservation (set with `options`).
    var reservationID: UUID?
    /// The cost of the last finished job (hosted), for the Gallery record.
    private(set) var lastCostUSD: Double?

    private let service: CloudService
    private let library: ModelLibrary
    private let configs: SingleFileConfigs
    private var cancelAction: (() -> Void)?
    private var cancelled = false
    /// Polling interval for hosted requests (tests shorten it).
    var pollInterval: Duration = .milliseconds(1500)
    /// Downloads a provider output (tests substitute a stub).
    var fetcher: @Sendable (URL, URL) async throws -> Void = { try await CloudBackend.fetch($0, to: $1) }

    init(service: CloudService, library: ModelLibrary, configs: SingleFileConfigs) {
        self.service = service
        self.library = library
        self.configs = configs
    }

    func support(for model: RunnableModel) -> BackendSupport { .supported }

    func cancel() {
        cancelled = true
        cancelAction?()
    }

    func unload() async {}
    func shutdown() {}

    // MARK: Generate

    func generateImage(_ request: ImageGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ImageGenerationResult {
        let options = try begin()
        let started = Date()
        if options.provider.style == .hosted {
            let (files, seed) = try await runHosted(HostedRequest(image: request), kind: .image, model: model, options: options,
                                                    outputDirectory: outputDirectory, prefix: "image", onEvent: onEvent)
            return ImageGenerationResult(images: files, seed: seed ?? request.seed ?? 0, seconds: Date().timeIntervalSince(started), peakMemoryBytes: 0)
        }
        return try await runRented(kind: .image, model: model, options: options, onEvent: onEvent) { instance, modelPath, out in
            var request = request
            var extra: [String: JSONValue] = [:]
            if let file = PyTorchBackend.singleFile(of: model), let family = SingleFileConfigs.family(for: model.architecture) {
                extra["config_dir"] = .string(try await self.service.uploadConfigs(family, from: self.configs, to: instance))
                extra["single_file"] = .string(file.path)
                extra["pipeline_class"] = .string(family.pipelineClass)
            }
            for index in request.loras.indices {
                let lora = request.loras[index]
                let remote = try await instance.client.upload(lora.path, as: "loras/\(lora.id.hashValue.magnitude)-\(lora.path.lastPathComponent)")
                request.loras[index].path = URL(fileURLWithPath: remote)
            }
            if let image = request.initImage {
                request.initImage = URL(fileURLWithPath: try await instance.client.upload(image, as: "start/\(UUID().uuidString)-\(image.lastPathComponent)"))
            }
            return ("generate_image", PyTorchBackend.imageParameters(for: request, model: model, modelPath: modelPath, outputDirectory: out, extra: extra), request.steps)
        } finish: { result, client in
            var images: [URL] = []
            for path in (result["images"]?.array ?? []).compactMap(\.string) {
                let local = outputDirectory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
                try await client.download(path, to: local)
                images.append(local)
            }
            var image = PyTorchBackend.imageResult(result, peak: 0)
            image.images = images
            return image
        }
    }

    func generateAudio(_ request: AudioGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> AudioGenerationResult {
        let options = try begin()
        let started = Date()
        if options.provider.style == .hosted {
            let (files, seed) = try await runHosted(HostedRequest(audio: request), kind: .audio, model: model, options: options,
                                                    outputDirectory: outputDirectory, prefix: "music", onEvent: onEvent)
            var peaks: [[Float]] = []
            for file in files { peaks.append(await WaveformCache.shared.peaks(for: file)) }
            return AudioGenerationResult(files: files, seed: seed ?? request.seed ?? 0, seconds: Date().timeIntervalSince(started),
                                         peakMemoryBytes: 0, sampleRate: 44_100, peaks: peaks)
        }
        return try await runRented(kind: .audio, model: model, options: options, onEvent: onEvent) { instance, modelPath, out in
            var reference: String?
            if let file = request.referenceAudio {
                reference = try await instance.client.upload(file, as: "reference/\(UUID().uuidString)-\(file.lastPathComponent)")
            }
            return ("generate_audio", PyTorchBackend.audioParameters(request, model: model, modelPath: modelPath, outputDirectory: out,
                                                                     referencePath: reference), request.steps)
        } finish: { result, client in
            var audio = PyTorchBackend.audioResult(result, peak: 0)
            var files: [URL] = []
            for path in (result["files"]?.array ?? []).compactMap(\.string) {
                let local = outputDirectory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
                try await client.download(path, to: local)
                files.append(local)
            }
            audio.files = files
            return audio
        }
    }

    func generateVideo(_ request: VideoGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> VideoGenerationResult {
        let options = try begin()
        let started = Date()
        let request = request.normalized(for: model.architecture)
        if options.provider.style == .hosted {
            var hosted = HostedRequest(video: request)
            if let image = request.startImage { hosted.startImageDataURL = try Self.dataURL(for: image) }
            let (files, seed) = try await runHosted(hosted, kind: .video, model: model, options: options,
                                                    outputDirectory: outputDirectory, prefix: "video", onEvent: onEvent)
            return VideoGenerationResult(files: files, seed: seed ?? request.seed ?? 0, seconds: Date().timeIntervalSince(started),
                                         peakMemoryBytes: 0, width: request.width, height: request.height, frames: request.frames, fps: request.fps)
        }
        return try await runRented(kind: .video, model: model, options: options, onEvent: onEvent) { instance, modelPath, out in
            var start: String?
            if let image = request.startImage {
                start = try await instance.client.upload(image, as: "start/\(UUID().uuidString)-\(image.lastPathComponent)")
            }
            return ("generate_video", PyTorchBackend.videoParameters(request, model: model, modelPath: modelPath, outputDirectory: out,
                                                                     startImagePath: start), request.steps)
        } finish: { result, client in
            // Raw frames come back and are encoded here, exactly as for local runs.
            var videos: [JSONValue] = []
            for video in result["videos"]?.array ?? [] {
                guard case .object(var fields) = video, let path = fields["frames_file"]?.string else { continue }
                let local = outputDirectory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
                try await client.download(path, to: local)
                fields["frames_file"] = .string(local.path)
                if let audio = fields["audio_file"]?.string {
                    let localAudio = outputDirectory.appendingPathComponent(URL(fileURLWithPath: audio).lastPathComponent)
                    try await client.download(audio, to: localAudio)
                    fields["audio_file"] = .string(localAudio.path)
                }
                videos.append(.object(fields))
            }
            guard case .object(var fields) = result else { throw GenerationError.failed("The instance returned no video.") }
            fields["videos"] = .array(videos)
            onEvent(.phase("encoding"))
            return try await PyTorchBackend.videoResult(.object(fields), request: request, model: model, peak: 0)
        }
    }

    // MARK: Hosted

    private func begin() throws -> CloudRunOptions {
        guard let options else { throw GenerationError.failed("No cloud provider was chosen for this job.") }
        cancelled = false
        lastCostUSD = nil
        // Checked again now, not only at confirmation: other jobs may have run or been
        // confirmed since, and this job's own reservation mustn't count against it.
        let decision = service.limitCheck(options.estimate, excluding: reservationID)
        if let message = SpendLimits.message(decision, estimate: options.estimate.usd + options.estimate.idleUSD) {
            throw GenerationError.failed("Not started: " + message)
        }
        return options
    }

    /// The queue confirmed a cloud job: hold its estimate against the limits until it ends.
    func reserve(_ jobID: UUID, options: CloudRunOptions) { service.reserve(jobID, estimate: options.estimate) }
    func releaseReservation(_ jobID: UUID) { service.releaseReservation(jobID) }

    private func runHosted(_ request: HostedRequest, kind: CloudJobKind, model: RunnableModel, options: CloudRunOptions,
                           outputDirectory: URL, prefix: String,
                           onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ([URL], UInt32?) {
        guard let hostedModel = HostedCatalog.models.first(where: { $0.id == options.hostedModelID && $0.provider == options.provider }) else {
            throw GenerationError.failed("That hosted model isn\u{2019}t available any more.")
        }
        let provider: HostedProvider
        do { provider = try service.hosted(options.provider) } catch { throw GenerationError.failed(error.localizedDescription) }
        let job = service.record(CloudJob(provider: options.provider, kind: kind, modelName: model.name, remoteModel: hostedModel.id,
                                          estimatedUSD: options.estimate.usd, uploadSummary: options.uploadSummary))
        // The active record now counts the estimate in `spentThisMonth`; don't count it twice.
        if let reservationID { service.releaseReservation(reservationID) }
        onEvent(.status("Sending to \(options.provider.title)\u{2026}"))
        defer { cancelAction = nil; service.save() }
        do {
            // Models without batching run once per output.
            let calls = Int((Double(max(1, request.count)) / Double(max(1, hostedModel.maxPerCall))).rounded(.up))
            var urls: [URL] = []
            var seed: UInt32?
            for call in 0..<calls {
                var single = request
                single.count = min(hostedModel.maxPerCall, request.count - call * hostedModel.maxPerCall)
                if let base = request.seed, call > 0 { single.seed = base &+ UInt32(call) }
                let handle = try await provider.submit(hostedModel, input: hostedModel.input(single))
                job.remoteID = handle.id
                job.status = .running
                service.save()
                cancelAction = { Task { try? await provider.cancel(handle, model: hostedModel) } }
                let (outputs, outputSeed) = try await poll(handle, provider: provider, model: hostedModel, onEvent: onEvent)
                urls += outputs
                seed = seed ?? outputSeed
            }
            job.status = .downloading
            onEvent(.status("Downloading the result\u{2026}"))
            var files: [URL] = []
            let stem = PyTorchBackend.fileStem(prefix: prefix)
            for (index, url) in urls.enumerated() {
                let ext = url.pathExtension.isEmpty ? (kind == .video ? "mp4" : kind == .audio ? "wav" : "png") : url.pathExtension.lowercased()
                let destination = outputDirectory.appendingPathComponent(urls.count == 1 ? "\(stem).\(ext)" : "\(stem)-\(index + 1).\(ext)")
                try await fetcher(url, destination)
                files.append(destination)
            }
            job.costUSD = options.estimate.usd
            job.status = .completed
            lastCostUSD = options.estimate.usd
            return (files, seed)
        } catch {
            let mapped = map(error)
            job.status = mapped == .cancelled ? .cancelled : .failed
            job.errorMessage = mapped == .cancelled ? nil : mapped.localizedDescription
            throw mapped
        }
    }

    private func poll(_ handle: HostedHandle, provider: HostedProvider, model: HostedModel,
                      onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ([URL], UInt32?) {
        var failures = 0
        while true {
            if cancelled { throw GenerationError.cancelled }
            do {
                switch try await provider.status(handle, model: model) {
                case .queued(let position):
                    onEvent(.status(position.map { "In \(provider.kind.title)\u{2019}s queue (position \($0 + 1))\u{2026}" } ?? "Waiting for \(provider.kind.title)\u{2026}"))
                case .running:
                    onEvent(.status("Generating on \(provider.kind.title)\u{2026}"))
                case .succeeded(let outputs, let seed):
                    return (outputs, seed)
                case .failed(let message):
                    throw GenerationError.failed("\(provider.kind.title): \(message)")
                case .cancelled:
                    throw GenerationError.cancelled
                }
                failures = 0
            } catch let error as URLError where RemoteWorkerClient.isTransient(error) {
                // Keep polling through network drops: the request keeps running at the provider.
                failures += 1
                guard failures < 120 else { throw GenerationError.failed("Lost contact with \(provider.kind.title) for too long. The result may still appear in your account there.") }
                onEvent(.status("Connection lost. Retrying; the job keeps running at \(provider.kind.title)\u{2026}"))
                try await Task.sleep(for: .seconds(min(10, 2 * failures)))
                continue
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    // MARK: Rented GPU

    private func runRented<Result>(kind: CloudJobKind, model: RunnableModel, options: CloudRunOptions,
                                   onEvent: @escaping @MainActor (GenerationEvent) -> Void,
                                   prepare: (CloudService.ActiveInstance, String, String) async throws -> (String, JSONValue, Int),
                                   finish: (JSONValue, RemoteWorkerClient) async throws -> Result) async throws -> Result {
        guard let gpu = options.gpu else { throw GenerationError.failed("No GPU was chosen for this job.") }
        guard let installed = library.model(id: model.id), let descriptor = installed.descriptor, descriptor.source == .huggingFace else {
            throw GenerationError.unsupportedModel("Only models downloaded from Hugging Face can run on a rented GPU (the instance downloads the model there). Use a hosted model, or download this model\u{2019}s Hugging Face version.")
        }
        let job = service.record(CloudJob(provider: .runpod, kind: kind, modelName: model.name, remoteModel: "\(descriptor.sourceID) on \(gpu.name)",
                                          estimatedUSD: options.estimate.usd, uploadSummary: options.uploadSummary))
        var limitHit = false
        var instance: CloudService.ActiveInstance?
        defer {
            cancelAction = nil
            if instance != nil { service.jobFinished() }
            service.save()
        }
        do {
            job.status = .startingInstance
            instance = try await service.ensureInstance(gpu: gpu) { text in onEvent(.status(text)) }
            guard let instance else { throw GenerationError.failed("No instance.") }
            job.instanceID = instance.record.id
            if cancelled { throw GenerationError.cancelled }
            instance.client.onStatus = { text in Task { @MainActor in onEvent(.status(text)) } }

            job.status = .uploading
            onEvent(.status("Downloading \(model.name) on the instance\u{2026}"))
            let files = DownloadPlanner.files(for: model.variant, in: descriptor).map(\.path)
            let modelPath = try await instance.client.downloadModel(repo: descriptor.sourceID, revision: descriptor.revision, files: files)
            let outputs = "\(instance.workspace)/outputs/\(job.id.uuidString)"
            let (method, params, steps) = try await prepare(instance, modelPath, outputs)
            if cancelled { throw GenerationError.cancelled }

            job.status = .running
            service.save()
            let client = instance.client
            cancelAction = { client.control("cancel") }
            // Stop at the per-job limit: billed time × rate must stay under it.
            let perSecond = instance.record.costPerHour / 3600
            let allowed = perSecond > 0 ? (serviceJobLimit() / perSecond) : .infinity
            let started = Date()
            let watchdog = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if Date().timeIntervalSince(started) > allowed {
                        limitHit = true
                        client.control("cancel")
                        return
                    }
                }
            }
            defer { watchdog.cancel() }
            onEvent(.loadingModel)
            let result = try await client.run(method, params) { method, params in
                guard method == "progress" else { return }
                let step = params["step"]?.int ?? 0
                let total = params["total"]?.int ?? steps
                let preview = params["preview"]?.string.flatMap { Data(base64Encoded: $0) }
                let phase = params["phase"]?.string
                Task { @MainActor in
                    onEvent(.progress(step: step, total: total, preview: preview))
                    if let phase { onEvent(.phase(phase)) }
                }
            }
            job.status = .downloading
            onEvent(.status("Downloading the result\u{2026}"))
            let value = try await finish(result, client)
            job.status = .completed
            return value
        } catch {
            var mapped = map(error)
            if limitHit { mapped = .failed("Stopped at your \(SpendLimits.usd(serviceJobLimit())) per-job limit. Raise it in Settings \u{2192} Cloud for longer jobs.") }
            job.status = mapped == .cancelled ? .cancelled : .failed
            job.errorMessage = mapped == .cancelled ? nil : mapped.localizedDescription
            throw mapped
        }
    }

    private func serviceJobLimit() -> Double { service.jobLimitUSD }

    // MARK: Helpers

    private func map(_ error: Error) -> GenerationError {
        if cancelled { return .cancelled }
        switch error {
        case let error as GenerationError: return error
        case let error as WorkerError:
            switch error {
            case .remote(code: "cancelled", _): return .cancelled
            case .remote(code: "out_of_memory", let message): return .failed("The cloud GPU ran out of memory. Choose a GPU with more memory, or lower the size. (\(message))")
            case .remote(code: "unauthorized", let message): return .failed(message + " If the model is gated, accept its license on Hugging Face and allow sending your token to instances in Settings \u{2192} Cloud.")
            default: return .failed(error.localizedDescription)
            }
        case is CancellationError: return .cancelled
        default: return .failed(error.localizedDescription)
        }
    }

    /// Downloads a provider output (public, signed CDN URLs; no credentials sent).
    static func fetch(_ url: URL, to destination: URL) async throws {
        let (temporary, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw GenerationError.failed("The result couldn\u{2019}t be downloaded from the provider.")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// A start picture for hosted image-to-video: JPEG, at most 1280 px, as a data URL.
    static func dataURL(for image: URL) throws -> String {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("mf-start-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try TrainingDataset.writeResized(image, shortSide: 1280, to: temporary)
        return "data:image/png;base64," + (try Data(contentsOf: temporary)).base64EncodedString()
    }
}
