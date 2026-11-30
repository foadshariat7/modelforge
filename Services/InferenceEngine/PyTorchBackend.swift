import Foundation

/// Image, video and audio generation with PyTorch on the Apple GPU (diffusers,
/// transformers), through one Python worker. The worker keeps the last model
/// loaded, so repeated generations with the same model skip loading; switching
/// to a model of another kind unloads the previous one first.
@MainActor
final class PyTorchBackend: InferenceBackend {
    let kind: InferenceBackendKind = .pytorchMPS
    private let runtime: PythonRuntime
    private var client: PythonWorkerClient?
    private var activeRequestID: Int?
    /// The current job's cancel request. A new flag per job, created before any
    /// preparation, set by `cancel()` and never reset by a later stage (config
    /// download, engine start, the worker call, video encoding).
    private var jobCancellation: CancellationFlag?
    /// Configs for single-file checkpoints, fetched once per family (tests substitute one).
    var configs: SingleFileConfigs
    /// The app's memory budget: the engine frees least recently used models to stay inside it
    /// when several are loaded (Phase 5). Nil keeps one model at a time, as before.
    var budgetBytes: () -> UInt64? = { nil }

    init(runtime: PythonRuntime) {
        self.runtime = runtime
        self.configs = SingleFileConfigs(root: runtime.layout.root.appendingPathComponent("configs", isDirectory: true))
    }

    /// The weight file of a single-file checkpoint (no model_index.json), if that's what `model` is.
    static func singleFile(of model: RunnableModel) -> ModelFile? {
        guard !FileManager.default.fileExists(atPath: model.folder.appendingPathComponent("model_index.json").path) else { return nil }
        let weights = model.variant.files.filter { WeightsLayoutResolver.isWeightFile($0.path) }
        return weights.count == 1 ? weights.first : nil
    }

    func support(for model: RunnableModel) -> BackendSupport {
        // What the file is (category, quantization, experts) comes first: the same rules
        // Discover, the Library and workflow validation use.
        guard !model.isLoRA else { return layoutSupport(for: model) }
        let profile = model.profile
        if let reason = ModelCompatibility.identityCheck(profile) { return .unsupported(reason) }
        let layout = layoutSupport(for: model)
        guard layout == .supported else { return layout }
        if let reason = ModelCompatibility.quantizationCheck(profile) { return .unsupported(reason) }
        return .supported
    }

    /// The engine's own rules: which layouts and pipelines it can load.
    func layoutSupport(for model: RunnableModel) -> BackendSupport {
        let fm = FileManager.default
        let hasPipeline = fm.fileExists(atPath: model.folder.appendingPathComponent("model_index.json").path)
        switch model.mediaKind {
        case .image?:
            if hasPipeline { return .supported }
            guard let file = Self.singleFile(of: model) else {
                return .unsupported("This model\u{2019}s files don\u{2019}t form a pipeline ModelForge can load. Download the full pipeline (diffusers) version from Discover.")
            }
            guard file.format == .safetensors || file.format == .pickle else {
                return .unsupported("\(file.format.title) image checkpoints need the MLX engine, which isn\u{2019}t available yet.")
            }
            guard SingleFileConfigs.family(for: model.architecture) != nil else {
                return .unsupported("Single-file \(model.architecture.title) checkpoints aren\u{2019}t supported yet. ModelForge runs single-file SD 1.5 and SDXL models (including Pony and Illustrious); for other families, download the full pipeline version.")
            }
            return .supported
        case .audio?:
            if hasPipeline, [.stableAudio, .audioLDM2].contains(model.architecture) { return .supported }
            if let data = try? Data(contentsOf: model.folder.appendingPathComponent("config.json")),
               let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (config["model_type"] as? String)?.hasPrefix("musicgen") == true {
                return .supported
            }
            return .unsupported("ModelForge can run MusicGen, Stable Audio Open and AudioLDM 2 so far. \(model.name) isn\u{2019}t one of them.")
        case .video?:
            guard hasPipeline, let pipeline = model.pipelineClass else {
                return .unsupported(Self.singleFileVideoMessage(model))
            }
            guard Self.videoPipelines.contains(pipeline) else {
                return .unsupported("ModelForge can run LTX-Video, LTX-2, Wan, CogVideoX and HunyuanVideo so far. \(model.name) uses \(pipeline), which isn\u{2019}t supported yet.")
            }
            return .supported
        default:
            return .unsupported("\(model.name) isn\u{2019}t an image, video or audio model.")
        }
    }

    /// Why a single video checkpoint can't run, with what to get instead.
    static func singleFileVideoMessage(_ model: RunnableModel) -> String {
        let files = model.variant.files.map(\.fileName).joined(separator: " ").lowercased()
        var parts = ["This is a single checkpoint file in ComfyUI\u{2019}s layout. It holds only the video model itself (no text encoder or VAE), and ModelForge runs video models as complete diffusers pipelines."]
        if files.contains("fp8") || files.contains("int8") || files.contains("nvfp4") || files.contains(".gguf") {
            parts.append("Its FP8/int8/GGUF quantization is also ComfyUI-specific.")
        }
        let isLTX2 = model.architecture == .ltx2 || model.name.lowercased().contains("ltx-2") || model.name.lowercased().contains("ltx2")
        switch isLTX2 ? .ltx2 : model.architecture {
        case .ltx2: parts.append("For LTX-2.5, download Lightricks/LTX-2.5-Diffusers from Discover (accept its license on Hugging Face first).")
        case .ltxVideo: parts.append("Download a Lightricks LTX-Video repository (diffusers layout) from Discover.")
        default: parts.append("Download the full pipeline (diffusers) version of this model from Discover.")
        }
        return parts.joined(separator: " ")
    }

    /// Mirrors `SUPPORTED` in mf_video_backend.py.
    static let videoPipelines: Set<String> = [
        "LTXPipeline", "LTXImageToVideoPipeline", "LTXConditionPipeline",
        "LTX2Pipeline", "LTX2ImageToVideoPipeline",
        "WanPipeline", "WanImageToVideoPipeline",
        "CogVideoXPipeline", "CogVideoXImageToVideoPipeline",
        "HunyuanVideoPipeline", "HunyuanVideoImageToVideoPipeline",
        "HunyuanVideo15Pipeline", "HunyuanVideo15ImageToVideoPipeline",
    ]

    /// Whether a video model can take a start image, and whether it needs one.
    static func startImageSupport(for model: RunnableModel) -> (supported: Bool, required: Bool) {
        let pipeline = model.pipelineClass ?? ""
        let rules = VideoRules.forModel(model)
        let required = pipeline.contains("ImageToVideo") || rules.requiresStartImage
        let ltx = pipeline.hasPrefix("LTX")
        // Wan 2.2 TI2V-5B takes a start image through its image-to-video sibling pipeline (Phase 6).
        return (required || ltx || (rules.variant == .wan22TI2V && pipeline.hasPrefix("Wan")), required)
    }

    func generateImage(_ request: ImageGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ImageGenerationResult {
        let cancellation = beginJob()
        defer { endJob(cancellation) }
        var extra = try await singleFileParameters(model, cancellation: cancellation, onEvent: onEvent)
        if let vae = request.vae {
            extra["vae"] = try await vaeParameters(vae, cancellation: cancellation, onEvent: onEvent)
        }
        if let budget = budgetBytes() { extra["memory_budget"] = .number(Double(budget)) }
        let params = Self.imageParameters(for: request, model: model, modelPath: model.folder.path, outputDirectory: outputDirectory.path, extra: extra)
        let (result, peak) = try await run("generate_image", params, model: model, totalSteps: request.steps, cancellation: cancellation, onEvent: onEvent)
        return Self.imageResult(result, peak: peak)
    }

    func generateAudio(_ request: AudioGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> AudioGenerationResult {
        let cancellation = beginJob()
        defer { endJob(cancellation) }
        let params = Self.audioParameters(request, model: model, modelPath: model.folder.path, outputDirectory: outputDirectory.path)
        let (result, peak) = try await run("generate_audio", params, model: model, totalSteps: request.steps, cancellation: cancellation, onEvent: onEvent)
        return Self.audioResult(result, peak: peak)
    }

    func generateVideo(_ request: VideoGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> VideoGenerationResult {
        let cancellation = beginJob()
        defer { endJob(cancellation) }
        let request = request.normalized(for: model)
        var params = Self.videoParameters(request, model: model, modelPath: model.folder.path, outputDirectory: outputDirectory.path)
        // Video to video: the app reads the source clip into raw frames for the engine (Phase 6).
        var sourceFrames: URL?
        defer { if let sourceFrames { try? FileManager.default.removeItem(at: sourceFrames) } }
        if let source = request.sourceVideo, case .object(var object) = params {
            onEvent(.status("Reading the source video"))
            let raw = outputDirectory.appendingPathComponent("source-\(UUID().uuidString.prefix(6)).rgb")
            do {
                let images = try await VideoFrames.frames(source, count: request.frames, fps: request.fps, width: request.width,
                                                          height: request.height, cancellation: cancellation)
                try VideoFrames.writeRaw(images, width: request.width, height: request.height, to: raw)
            } catch {
                if cancellation.isSet { throw GenerationError.cancelled }
                throw GenerationError.failed("The source video couldn\u{2019}t be read: \(error.localizedDescription)")
            }
            sourceFrames = raw
            object["source_video"] = ["frames_file": .string(raw.path), "width": .number(Double(request.width)),
                                      "height": .number(Double(request.height)), "frames": .number(Double(request.frames))]
            params = .object(object)
        }
        let (result, peak) = try await run("generate_video", params, model: model, totalSteps: request.steps, cancellation: cancellation, onEvent: onEvent)
        onEvent(.phase("encoding"))
        return try await Self.videoResult(result, request: request, model: model, peak: peak, cancellation: cancellation)
    }

    /// For a single-file checkpoint: its file, pipeline class and config folder (fetched once per
    /// family, about 3 MB). Empty for pipeline folders.
    func singleFileParameters(_ model: RunnableModel, cancellation: CancellationFlag?,
                              onEvent: @MainActor (GenerationEvent) -> Void) async throws -> [String: JSONValue] {
        guard let file = Self.singleFile(of: model), let family = SingleFileConfigs.family(for: model.architecture) else { return [:] }
        return [
            "config_dir": .string(try await configFolder(family, title: model.architecture.title, cancellation: cancellation, onEvent: onEvent)),
            "single_file": .string(file.path),
            "pipeline_class": .string(family.pipelineClass),
        ]
    }

    private func configFolder(_ family: SingleFileConfigs.Family, title: String, cancellation: CancellationFlag?,
                              onEvent: @MainActor (GenerationEvent) -> Void) async throws -> String {
        if !configs.isReady(family) { onEvent(.startingEngine) }
        do {
            return try await configs.ensure(family).path
        } catch {
            if cancellation?.isSet == true { throw GenerationError.cancelled }
            throw GenerationError.failed("The first time you use a single-file \(title) model, ModelForge downloads its configuration files (about 3 MB) from Hugging Face. Connect to the internet and try again. (\(error.localizedDescription))")
        }
    }

    /// A standalone VAE as the worker loads it (Phase 5). Single files use their family's config.
    func vaeParameters(_ vae: VAESelection, cancellation: CancellationFlag?,
                       onEvent: @MainActor (GenerationEvent) -> Void) async throws -> JSONValue {
        var spec: [String: JSONValue] = [
            "path": .string(vae.folder.path), "name": .string(vae.name), "dtype": "float16",
            "expected_bytes": .number(Double(vae.sizeBytes)),
        ]
        if let file = vae.singleFile {
            spec["single_file"] = .string(file)
            let base: ModelArchitecture = vae.architecture == .sdxl ? .sdxl : .sd15
            if let family = SingleFileConfigs.family(for: base) {
                spec["config_dir"] = .string(try await configFolder(family, title: base.title, cancellation: cancellation, onEvent: onEvent))
            }
        }
        return .object(spec)
    }

    /// A ControlNet and its guide image as the worker uses them (Phase 5).
    static func controlParameters(_ control: ControlSelection) -> JSONValue {
        [
            "controlnet": ["path": .string(control.folder.path), "name": .string(control.name), "dtype": "float16",
                           "expected_bytes": .number(Double(control.sizeBytes))],
            "image": .string(control.image.path),
            "scale": .number(control.strength),
            "preprocess": control.detectEdges ? "canny" : "none",
        ]
    }

    /// The model part of a request, the same for `generate_image` and the fine-grained nodes, so
    /// both find the same loaded pipeline in the worker.
    static func pipelineIdentity(_ model: RunnableModel, modelPath: String) -> [String: JSONValue] {
        let fileNames = model.variant.files.map(\.fileName)
        let variant: JSONValue = fileNames.contains { $0.contains(".fp16.") } ? "fp16" : .null
        return [
            "path": .string(modelPath),
            "model_name": .string(model.name),
            "variant": variant,
            "dtype": "float16",
            // What the family needs (preview projection, latent shape): the worker doesn't guess.
            "family": ImageFamilies.adapter(for: model.architecture).workerFacts,
            // Roughly the weights' size: the worker frees other models first when it won't fit.
            "expected_bytes": .number(Double(model.variant.diskBytes)),
        ]
    }

    // MARK: Requests and results (shared with the cloud backend, which runs the same worker remotely)

    static func imageResult(_ result: JSONValue, peak: UInt64) -> ImageGenerationResult {
        let images = (result["images"]?.array ?? []).compactMap { $0.string }.map { URL(fileURLWithPath: $0) }
        return ImageGenerationResult(
            images: images,
            seed: UInt32(truncatingIfNeeded: result["seed"]?.int ?? 0),
            seconds: result["seconds"]?.double ?? 0,
            peakMemoryBytes: max(peak, UInt64(result["peak_mps_bytes"]?.double ?? 0))
        )
    }

    static func audioParameters(_ request: AudioGenerationRequest, model: RunnableModel, modelPath: String, outputDirectory: String,
                                referencePath: String? = nil) -> JSONValue {
        var params: [String: JSONValue] = [
            "path": .string(modelPath),
            "model_name": .string(model.name),
            "prompt": .string(request.prompt),
            "negative_prompt": .string(request.negativePrompt),
            "duration": .number(min(request.durationSeconds, AudioGenerationRequest.maxDuration(for: model.architecture))),
            "guidance": .number(request.guidance),
            "steps": .number(Double(request.steps)),
            "count": .number(Double(request.count)),
            "format": .string(request.format.rawValue),
            "output_dir": .string(outputDirectory),
            "file_stem": .string(Self.fileStem(prefix: "music")),
        ]
        if let seed = request.seed { params["seed"] = .number(Double(seed)) }
        if let reference = referencePath ?? request.referenceAudio?.path { params["reference_audio"] = .string(reference) }
        return .object(params)
    }

    static func audioResult(_ result: JSONValue, peak: UInt64) -> AudioGenerationResult {
        let files = (result["files"]?.array ?? []).compactMap { $0.string }.map { URL(fileURLWithPath: $0) }
        let peaks = (result["peaks"]?.array ?? []).map { ($0.array ?? []).map { Float($0.double ?? 0) } }
        return AudioGenerationResult(
            files: files,
            seed: UInt32(truncatingIfNeeded: result["seed"]?.int ?? 0),
            seconds: result["seconds"]?.double ?? 0,
            peakMemoryBytes: max(peak, UInt64(result["peak_mps_bytes"]?.double ?? 0)),
            sampleRate: result["sample_rate"]?.int ?? 0,
            peaks: peaks
        )
    }

    /// `request` must already be normalized for the model's family.
    static func videoParameters(_ request: VideoGenerationRequest, model: RunnableModel, modelPath: String, outputDirectory: String,
                                startImagePath: String? = nil) -> JSONValue {
        var params: [String: JSONValue] = [
            "path": .string(modelPath),
            "model_name": .string(model.name),
            "prompt": .string(request.prompt),
            "negative_prompt": .string(request.negativePrompt),
            "width": .number(Double(request.width)),
            "height": .number(Double(request.height)),
            "frames": .number(Double(request.frames)),
            "fps": .number(request.fps),
            "steps": .number(Double(request.steps)),
            "guidance": .number(request.guidance),
            "count": .number(Double(request.count)),
            // Decoding a whole clip at once can exceed the model's own size; Wan is the exception (VideoFamilies).
            "vae_tiling": .bool(VideoRules.forModel(model).vaeTiling),
            "output_dir": .string(outputDirectory),
            "file_stem": .string(Self.fileStem(prefix: "video")),
        ]
        if let seed = request.seed { params["seed"] = .number(Double(seed)) }
        if let image = startImagePath ?? request.startImage?.path { params["start_image"] = .string(image) }
        if let guidance2 = request.guidance2 { params["guidance2"] = .number(guidance2) }
        if let loras = request.loras, !loras.isEmpty {
            params["loras"] = .array(loras.map { ["name": .string($0.name), "path": .string($0.path.path), "weight": .number($0.weight)] })
        }
        if let strength = request.strength, request.sourceVideo != nil { params["strength"] = .number(strength) }
        return .object(params)
    }

    /// Encodes the worker's raw frames (local paths) to MP4 and deletes them. When
    /// `cancellation` is set, stops (deleting the partial and already-encoded MP4s) and
    /// throws `GenerationError.cancelled`.
    static func videoResult(_ result: JSONValue, request: VideoGenerationRequest, model: RunnableModel, peak: UInt64,
                            cancellation: CancellationFlag? = nil) async throws -> VideoGenerationResult {
        let started = Date()
        let fps = result["fps"]?.double ?? request.fps
        let seed = UInt32(truncatingIfNeeded: result["seed"]?.int ?? 0)
        let comment = Self.metadataComment(request, model: model, seed: seed)
        var files: [URL] = []
        var first: VideoEncoder.Input?
        for video in result["videos"]?.array ?? [] {
            guard let path = video["frames_file"]?.string else { continue }
            let raw = URL(fileURLWithPath: path)
            let audio = video["audio_file"]?.string.map { URL(fileURLWithPath: $0) }
            let input = VideoEncoder.Input(framesFile: raw, width: video["width"]?.int ?? 0, height: video["height"]?.int ?? 0,
                                           frames: video["frames"]?.int ?? 0, fps: fps, audioFile: audio)
            defer {
                try? FileManager.default.removeItem(at: raw)
                if let audio { try? FileManager.default.removeItem(at: audio) }
            }
            do {
                if cancellation?.isSet == true { throw CancellationError() }
                let output = raw.deletingPathExtension().appendingPathExtension("mp4")
                files.append(try await VideoEncoder.encode(input, codec: request.codec, to: output, comment: comment, cancellation: cancellation))
            } catch {
                if error is CancellationError || cancellation?.isSet == true {
                    for file in files { try? FileManager.default.removeItem(at: file) }
                    throw GenerationError.cancelled
                }
                throw GenerationError.failed(error.localizedDescription)
            }
            first = first ?? input
        }
        guard !files.isEmpty else { throw GenerationError.failed("The engine didn\u{2019}t return any video.") }
        return VideoGenerationResult(
            files: files, seed: seed,
            seconds: (result["seconds"]?.double ?? 0) + Date().timeIntervalSince(started),
            peakMemoryBytes: max(peak, UInt64(result["peak_mps_bytes"]?.double ?? 0)),
            width: first?.width ?? request.width, height: first?.height ?? request.height,
            frames: first?.frames ?? request.frames, fps: fps)
    }

    /// Settings embedded in the MP4's comment, like the PNG metadata for images.
    static func metadataComment(_ request: VideoGenerationRequest, model: RunnableModel, seed: UInt32) -> String {
        let fields: [String: Any] = [
            "model": model.name, "prompt": request.prompt, "negative_prompt": request.negativePrompt,
            "width": request.width, "height": request.height, "frames": request.frames, "fps": request.fps,
            "steps": request.steps, "guidance": request.guidance, "seed": seed,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Shared plumbing: engine start, memory sampling, progress, cancel, error mapping.
    private func run(_ method: String, _ params: JSONValue, model: RunnableModel?, totalSteps: Int, cancellation: CancellationFlag,
                     onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> (JSONValue, UInt64) {
        if cancellation.isSet { throw GenerationError.cancelled } // cancelled while preparing
        guard runtime.status(of: .diffusers).isReady else { throw GenerationError.engineNotInstalled }
        if let model, case .unsupported(let reason) = support(for: model) { throw GenerationError.unsupportedModel(reason) }

        let client = try await runningClient(onEvent: onEvent)
        if cancellation.isSet { throw GenerationError.cancelled }

        // Sample the engine's memory while it works.
        let sampler = MemorySampler(client: client)
        let samplerTask = Task { @MainActor in
            while !Task.isCancelled {
                if let reading = sampler.sample() { onEvent(.memory(current: reading.current, peak: reading.peak)) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { samplerTask.cancel() }

        if model != nil { onEvent(.loadingModel) }
        activeRequestID = client.upcomingRequestID
        defer { activeRequestID = nil }

        do {
            let result = try await client.call(method, params) { method, params in
                guard method == "progress" else { return }
                let step = params["step"]?.int ?? 0
                let total = params["total"]?.int ?? totalSteps
                let preview = params["preview"]?.string.flatMap { Data(base64Encoded: $0) }
                let phase = params["phase"]?.string
                let stage = params["stage"]?.string
                Task { @MainActor in
                    onEvent(.progress(step: step, total: total, preview: preview))
                    if let phase { onEvent(.phase(phase)) }
                    // Which Wan 2.2 expert is working (Phase 6).
                    if let stage { onEvent(.status(stage)) }
                }
            }
            if let reading = sampler.sample() { onEvent(.memory(current: reading.current, peak: reading.peak)) }
            // The worker finished just as the cancel arrived: the result is discarded.
            if cancellation.isSet { throw GenerationError.cancelled }
            return (result, sampler.peak)
        } catch let error as WorkerError {
            if cancellation.isSet { throw GenerationError.cancelled }
            throw map(error)
        }
    }

    private func beginJob() -> CancellationFlag {
        let flag = CancellationFlag()
        jobCancellation = flag
        return flag
    }

    private func endJob(_ flag: CancellationFlag) {
        if jobCancellation === flag { jobCancellation = nil }
    }

    func cancel() {
        jobCancellation?.set()
        if let id = activeRequestID { client?.cancel(requestID: id) }
    }

    func unload() async {
        guard let client, client.isRunning else { return }
        _ = try? await client.call("unload")
    }

    // MARK: Models in memory (Phase 5)

    /// What the engine holds in memory now. Empty when the engine isn't running. Answered at once,
    /// even while a generation runs.
    func loadedObjects() async -> [LoadedEngineObject] {
        guard let client, client.isRunning, let result = try? await client.call("loaded_objects") else { return [] }
        return (result["objects"]?.array ?? []).compactMap(LoadedEngineObject.init)
    }

    /// Frees one loaded model, leaving the others.
    func release(models handles: [String]) async {
        guard let client, client.isRunning, !handles.isEmpty else { return }
        _ = try? await client.call("unload", ["handles": .array(handles.map { .string($0) })])
    }

    func shutdown() {
        client?.stop()
        client = nil
    }

    // MARK: Node calls

    fileprivate func beginNodeJob() -> CancellationFlag { beginJob() }
    fileprivate func endNodeJob(_ flag: CancellationFlag) { endJob(flag) }

    fileprivate func runNode(_ method: String, _ params: JSONValue, totalSteps: Int, cancellation: CancellationFlag,
                             onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> JSONValue {
        try await run(method, params, model: nil, totalSteps: totalSteps, cancellation: cancellation, onEvent: onEvent).0
    }

    /// A housekeeping call; ignored when the engine isn't running (nothing to free).
    fileprivate func workerCall(_ method: String, _ params: JSONValue) async {
        guard let client, client.isRunning else { return }
        _ = try? await client.call(method, params)
    }

    // MARK: Helpers

    private func runningClient(onEvent: @MainActor (GenerationEvent) -> Void) async throws -> PythonWorkerClient {
        if let client, client.isRunning { return client }
        onEvent(.startingEngine)
        let client = PythonWorkerClient(
            python: runtime.layout.python(.diffusers),
            script: runtime.workerScript,
            environment: runtime.environment(),
            logURL: runtime.layout.logs.appendingPathComponent("engine.log")
        )
        do {
            try await client.start()
        } catch let error as WorkerError {
            throw map(error)
        }
        self.client = client
        return client
    }

    static func imageParameters(for request: ImageGenerationRequest, model: RunnableModel, modelPath: String, outputDirectory: String,
                                extra: [String: JSONValue] = [:]) -> JSONValue {
        let megapixels = Double(request.width * request.height) / 1_048_576
        var params: [String: JSONValue] = [
            "backend": "diffusers",
            // Lower peak memory for large images (VAE decode dominates).
            "vae_tiling": .bool(megapixels > 1.6),
            "attention_slicing": .bool(request.estimateSettings(for: model.architecture).attentionSlicing),
            "prompt": .string(request.prompt),
            "negative_prompt": .string(request.negativePrompt),
            "width": .number(Double(request.width)),
            "height": .number(Double(request.height)),
            "steps": .number(Double(request.steps)),
            "batch": .number(Double(request.batchSize)),
            "output_dir": .string(outputDirectory),
            "file_stem": .string(Self.fileStem(prefix: "image")),
        ]
        params.merge(pipelineIdentity(model, modelPath: modelPath)) { current, _ in current }
        if let guidance = request.guidance { params["guidance"] = .number(guidance) }
        if let seed = request.seed { params["seed"] = .number(Double(seed)) }
        params["scheduler"] = .string(request.scheduler.rawValue)
        params["loras"] = .array(request.loras.map {
            ["name": .string($0.name), "path": .string($0.path.path), "weight": .number($0.weight)]
        })
        if let initImage = request.initImage {
            params["init_image"] = .string(initImage.path)
            params["strength"] = .number(request.strength)
        }
        if let embeddings = request.embeddings, !embeddings.isEmpty {
            params["embeddings"] = .array(embeddings.map { ["path": .string($0.path.path), "token": .string($0.token)] })
        }
        if let control = request.control { params["control"] = controlParameters(control) }
        params.merge(extra) { _, new in new }
        return .object(params)
    }

    private func map(_ error: WorkerError) -> GenerationError {
        switch error {
        case .remote(let code, let message):
            switch code {
            case "cancelled": return .cancelled
            case "out_of_memory": return .outOfMemory
            case "unsupported_layout", "img2img_unsupported", "lora_incompatible", "unknown_scheduler", "bad_format",
                 "i2v_unsupported", "i2v_required", "unsafe_pickle", "embedding_incompatible", "conditioning_mismatch",
                 "stale_handle", "bad_request":
                return .unsupportedModel(message)
            default: return .failed(message)
            }
        case .exited(let status, let details):
            client = nil
            if status == 9 || status == 137 { return .outOfMemory }
            return .engineStopped("The generation engine stopped unexpectedly. \(details)")
        default:
            return .failed(error.localizedDescription)
        }
    }

    static func fileStem(prefix: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(prefix)-\(formatter.string(from: .now))-\(UUID().uuidString.prefix(4))"
    }
}

/// A model or intermediate result the engine keeps in memory.
nonisolated struct LoadedEngineObject: Equatable, Sendable, Identifiable {
    var handle: String
    /// "pipeline", "vae", "controlnet", "conditioning" or "latent".
    var kind: String
    var bytes: UInt64
    /// For models: the folder (or file) it was loaded from.
    var path: String?
    /// A running workflow uses it (it won't be freed to make room).
    var inUse: Bool
    var idleSeconds: Double

    var id: String { handle }
    var isModel: Bool { ["pipeline", "vae", "controlnet"].contains(kind) }

    init?(_ json: JSONValue) {
        guard let handle = json["handle"]?.string, let kind = json["kind"]?.string else { return nil }
        self.handle = handle
        self.kind = kind
        bytes = UInt64(max(0, json["bytes"]?.double ?? 0))
        path = json["name"]?.string
        inUse = json["in_use"]?.bool ?? false
        idleSeconds = json["idle_seconds"]?.double ?? 0
    }

    init(handle: String, kind: String, bytes: UInt64, path: String?, inUse: Bool = false, idleSeconds: Double = 0) {
        self.handle = handle
        self.kind = kind
        self.bytes = bytes
        self.path = path
        self.inUse = inUse
        self.idleSeconds = idleSeconds
    }
}

// MARK: - Fine-grained image nodes (Phase 5)

/// What the fine-grained image nodes need from an engine: run one node operation, free run
/// objects, end a run. `PyTorchBackend` implements it; tests script it.
@MainActor
protocol ImageNodeEngine: AnyObject {
    /// The model part of a request (`PyTorchBackend.pipelineIdentity` plus single-file configs,
    /// LoRAs and embeddings).
    func modelParameters(_ spec: ModelSpec) async throws -> JSONValue
    func vaeParameters(_ vae: VAESelection) async throws -> JSONValue
    /// `image_encode_prompt`, `image_sample`, `image_decode`, `image_encode_image`, `image_upscale_latent`.
    func imageNodeCall(_ method: String, _ params: JSONValue, totalSteps: Int,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> JSONValue
    func releaseObjects(_ handles: [String]) async
    func endRun(_ runID: UUID) async
    func cancel()
    var budgetBytes: () -> UInt64? { get }
}

extension PyTorchBackend: ImageNodeEngine {
    func modelParameters(_ spec: ModelSpec) async throws -> JSONValue {
        var params = Self.pipelineIdentity(spec.model, modelPath: spec.model.folder.path)
        params.merge(try await singleFileParameters(spec.model, cancellation: nil, onEvent: { _ in })) { _, new in new }
        params["loras"] = .array(spec.loras.map { ["name": .string($0.name), "path": .string($0.path.path), "weight": .number($0.weight)] })
        params["embeddings"] = .array(spec.embeddings.map { ["path": .string($0.path.path), "token": .string($0.token)] })
        return .object(params)
    }

    func vaeParameters(_ vae: VAESelection) async throws -> JSONValue {
        try await vaeParameters(vae, cancellation: nil, onEvent: { _ in })
    }

    func imageNodeCall(_ method: String, _ params: JSONValue, totalSteps: Int,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> JSONValue {
        let cancellation = beginNodeJob()
        defer { endNodeJob(cancellation) }
        var params = params
        if case .object(var object) = params, let budget = budgetBytes() {
            object["memory_budget"] = .number(Double(budget))
            params = .object(object)
        }
        return try await runNode(method, params, totalSteps: totalSteps, cancellation: cancellation, onEvent: onEvent)
    }

    func releaseObjects(_ handles: [String]) async {
        guard !handles.isEmpty else { return }
        await workerCall("release_objects", ["handles": .array(handles.map { .string($0) })])
    }

    func endRun(_ runID: UUID) async {
        await workerCall("end_run", ["run_id": .string(runID.uuidString)])
    }
}

/// Tracks the engine process's current and peak memory footprint.
@MainActor
final class MemorySampler {
    private let client: PythonWorkerClient
    private(set) var peak: UInt64 = 0

    init(client: PythonWorkerClient) {
        self.client = client
    }

    func sample() -> (current: UInt64, peak: UInt64)? {
        guard let current = client.memoryFootprint() else { return nil }
        peak = max(peak, current)
        return (current, peak)
    }
}
