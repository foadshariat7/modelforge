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
        let required = pipeline.contains("ImageToVideo")
        let ltx = pipeline.hasPrefix("LTX")
        return (required || ltx, required)
    }

    func generateImage(_ request: ImageGenerationRequest, model: RunnableModel, outputDirectory: URL,
                       onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> ImageGenerationResult {
        let cancellation = beginJob()
        defer { endJob(cancellation) }
        var extra: [String: JSONValue] = [:]
        if let file = Self.singleFile(of: model), let family = SingleFileConfigs.family(for: model.architecture) {
            if !configs.isReady(family) { onEvent(.startingEngine) }
            do {
                extra["config_dir"] = .string(try await configs.ensure(family).path)
            } catch {
                if cancellation.isSet { throw GenerationError.cancelled }
                throw GenerationError.failed("The first time you use a single-file \(model.architecture.title) model, ModelForge downloads its configuration files (about 3 MB) from Hugging Face. Connect to the internet and try again. (\(error.localizedDescription))")
            }
            extra["single_file"] = .string(file.path)
            extra["pipeline_class"] = .string(family.pipelineClass)
        }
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
        let request = request.normalized(for: model.architecture)
        let params = Self.videoParameters(request, model: model, modelPath: model.folder.path, outputDirectory: outputDirectory.path)
        let (result, peak) = try await run("generate_video", params, model: model, totalSteps: request.steps, cancellation: cancellation, onEvent: onEvent)
        onEvent(.phase("encoding"))
        return try await Self.videoResult(result, request: request, model: model, peak: peak, cancellation: cancellation)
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
            // Decoding a whole clip at once can exceed the model's own size.
            "vae_tiling": .bool(true),
            "output_dir": .string(outputDirectory),
            "file_stem": .string(Self.fileStem(prefix: "video")),
        ]
        if let seed = request.seed { params["seed"] = .number(Double(seed)) }
        if let image = startImagePath ?? request.startImage?.path { params["start_image"] = .string(image) }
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
    private func run(_ method: String, _ params: JSONValue, model: RunnableModel, totalSteps: Int, cancellation: CancellationFlag,
                     onEvent: @escaping @MainActor (GenerationEvent) -> Void) async throws -> (JSONValue, UInt64) {
        if cancellation.isSet { throw GenerationError.cancelled } // cancelled while preparing
        guard runtime.status(of: .diffusers).isReady else { throw GenerationError.engineNotInstalled }
        if case .unsupported(let reason) = support(for: model) { throw GenerationError.unsupportedModel(reason) }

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

        onEvent(.loadingModel)
        activeRequestID = client.upcomingRequestID
        defer { activeRequestID = nil }

        do {
            let result = try await client.call(method, params) { method, params in
                guard method == "progress" else { return }
                let step = params["step"]?.int ?? 0
                let total = params["total"]?.int ?? totalSteps
                let preview = params["preview"]?.string.flatMap { Data(base64Encoded: $0) }
                let phase = params["phase"]?.string
                Task { @MainActor in
                    onEvent(.progress(step: step, total: total, preview: preview))
                    if let phase { onEvent(.phase(phase)) }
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

    func shutdown() {
        client?.stop()
        client = nil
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
        let fileNames = model.variant.files.map(\.fileName)
        let variant: JSONValue = fileNames.contains { $0.contains(".fp16.") } ? "fp16" : .null
        let megapixels = Double(request.width * request.height) / 1_048_576
        var params: [String: JSONValue] = [
            "backend": "diffusers",
            "path": .string(modelPath),
            "model_name": .string(model.name),
            "variant": variant,
            "dtype": "float16",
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
                 "i2v_unsupported", "i2v_required", "unsafe_pickle":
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
