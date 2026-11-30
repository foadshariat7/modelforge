import Foundation

/// Fine-grained image nodes (Phase 5) on the engine's object store. See `ImageNodes`.
extension EngineNodeBackend {
    func executeImageNode(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        switch invocation.node.type {
        case ImageNodes.loadVAE:
            let vae = try addOn(invocation.string("vae"), category: .vae, node: "Load VAE")
            return ["vae": .handle(store(.vae(.standalone(vae.vaeSelection, vae)), .vae))]

        case ImageNodes.loadEmbedding:
            guard case .textEncoder(var spec)? = object(invocation.inputs["textEncoder"]) else {
                throw NodeExecutionError.message("Connect a text encoder.")
            }
            let embedding = try addOn(invocation.string("embedding"), category: .embedding, node: "Load Embedding")
            if let problem = spec.model.embeddingProblem(embedding) { throw NodeExecutionError.message(problem) }
            guard let selection = embedding.embeddingSelection else {
                throw NodeExecutionError.message("\(embedding.name) has no file ModelForge can load as an embedding.")
            }
            if !spec.embeddings.contains(where: { $0.id == selection.id }) { spec.embeddings.append(selection) }
            progress(.status("Use \u{201C}\(selection.token)\u{201D} in a prompt"))
            return ["textEncoder": .handle(store(.textEncoder(spec), .textEncoder))]

        case ImageNodes.emptyLatent:
            let width = Self.snapped(invocation.number("width") ?? 1024)
            let height = Self.snapped(invocation.number("height") ?? 1024)
            let count = max(1, Int(invocation.number("count") ?? 1))
            return ["latent": .handle(store(latent: LatentRef(worker: nil, width: width, height: height, count: count)))]

        case ImageNodes.encodePrompt:
            guard case .textEncoder(let spec)? = object(invocation.inputs["textEncoder"]) else {
                throw NodeExecutionError.message("Connect a text encoder (from Load Model).")
            }
            try Self.checkFineNodes(spec.model)
            guard case .string(let text)? = invocation.inputs["text"] else { throw NodeExecutionError.message("Connect a prompt.") }
            let engine = try await holdEngine(invocation.runID, progress: progress)
            progress(.status("Encoding the prompt"))
            var params = try await base(invocation, engine)
            params["model"] = try await engine.modelParameters(spec)
            params["text"] = .string(text)
            let result = try await engine.imageNodeCall("image_encode_prompt", .object(params), totalSteps: 1,
                                                        onEvent: Self.progressMapper(progress, modelName: spec.model.name))
            guard let worker = result["handle"]?.string else { throw NodeExecutionError.message("The engine didn\u{2019}t return the encoded prompt.") }
            return ["conditioning": .handle(store(.conditioning(worker: worker, family: spec.model.architecture, text: text, control: nil), .conditioning))]

        case ImageNodes.applyControlNet:
            guard case .conditioning(let worker, let family, let text, _)? = object(invocation.inputs["conditioning"]) else {
                throw NodeExecutionError.message("Connect a prompt from Encode Prompt.")
            }
            guard case .media(let urls, _)? = invocation.inputs["image"], let image = urls.first else {
                throw NodeExecutionError.message("Connect a guide picture.")
            }
            let controlNet = try addOn(invocation.string("controlnet"), category: .controlNet, node: "Apply ControlNet")
            if let problem = ModelCompatibility.controlNetCheck(name: controlNet.name, base: controlNet.profile.baseArchitecture, model: family) {
                throw NodeExecutionError.message(problem)
            }
            let control = ControlSelection(id: controlNet.id, name: controlNet.name, folder: controlNet.folder, image: image,
                                           strength: invocation.number("strength") ?? 1,
                                           detectEdges: invocation.parameters["edges"]?.boolValue ?? true, sizeBytes: controlNet.variant.diskBytes)
            // The encoded prompt is shared, not copied: the run frees it once.
            return ["conditioning": .handle(store(.conditioning(worker: worker, family: family, text: text, control: control), .conditioning))]

        case ImageNodes.sample:
            return try await sample(invocation, progress: progress)

        case ImageNodes.decode:
            return try await decode(invocation, progress: progress)

        case ImageNodes.encodeImage:
            let vae = try vaeSource(invocation)
            guard case .media(let urls, _)? = invocation.inputs["image"], let image = urls.first else {
                throw NodeExecutionError.message("Connect a picture.")
            }
            let engine = try await holdEngine(invocation.runID, progress: progress)
            progress(.status("Encoding the picture"))
            var params = try await base(invocation, engine)
            params["vae"] = try await vaeParameters(vae, engine)
            params["image"] = .string(image.path)
            params["family"] = .string(Self.family(of: vae).rawValue)
            let result = try await engine.imageNodeCall("image_encode_image", .object(params), totalSteps: 1, onEvent: { _ in })
            guard let worker = result["handle"]?.string else { throw NodeExecutionError.message("The engine didn\u{2019}t return the latent.") }
            let latent = LatentRef(worker: worker, width: result["width"]?.int ?? 0, height: result["height"]?.int ?? 0, count: 1,
                                   family: Self.family(of: vae))
            return ["latent": .handle(store(latent: latent))]

        case ImageNodes.upscaleLatent:
            guard case .latent(var latent)? = object(invocation.inputs["latent"]) else { throw NodeExecutionError.message("Connect a latent.") }
            let factor = invocation.number("factor") ?? 1.5
            guard let worker = latent.worker else {
                // Not sampled yet: just a larger empty latent.
                latent.width = Self.snapped(Double(latent.width) * factor)
                latent.height = Self.snapped(Double(latent.height) * factor)
                return ["latent": .handle(store(latent: latent))]
            }
            let engine = try await holdEngine(invocation.runID, progress: progress)
            var params = try await base(invocation, engine)
            params["latent"] = .string(worker)
            params["factor"] = .number(factor)
            params["method"] = .string(invocation.string("method") ?? "bilinear")
            let result = try await engine.imageNodeCall("image_upscale_latent", .object(params), totalSteps: 1, onEvent: { _ in })
            guard let next = result["handle"]?.string else { throw NodeExecutionError.message("The engine didn\u{2019}t return the latent.") }
            latent.worker = next
            latent.width = result["width"]?.int ?? latent.width
            latent.height = result["height"]?.int ?? latent.height
            return ["latent": .handle(store(latent: latent))]

        default:
            throw WorkflowRequestBuilder.BuildError.unknownNode(invocation.definition.displayName)
        }
    }

    // MARK: Sample and Decode

    private func sample(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        guard case .model(let spec)? = object(invocation.inputs["model"]) else { throw NodeExecutionError.message("Connect a model.") }
        try Self.checkFineNodes(spec.model)
        guard case .conditioning(let positive, _, let positiveText, let control)? = object(invocation.inputs["positive"]) else {
            throw NodeExecutionError.message("Connect a prompt from Encode Prompt.")
        }
        var negativeText = ""
        var negative: String?
        if let value = invocation.inputs["negative"] {
            guard case .conditioning(let handle, _, let text, _)? = object(value) else { throw NodeExecutionError.message("Connect Avoid from Encode Prompt.") }
            negative = handle
            negativeText = text
        }
        guard case .latent(let input)? = object(invocation.inputs["latent"]) else {
            throw NodeExecutionError.message("Connect a latent (Empty Latent to start from noise).")
        }

        // Settings the family tunes: the node's own value when changed, else the model's recommendation.
        var request = ImageGenerationRequest.defaults(for: spec.model)
        if let steps = invocation.node.parameters["steps"]?.numberValue { request.steps = Int(steps) }
        if let guidance = invocation.node.parameters["guidance"]?.numberValue { request.guidance = guidance }
        request.scheduler = ImageNodes.scheduler(named: invocation.string("sampler"))
        if !ImageScheduler.available(for: spec.model.architecture).contains(request.scheduler) { request.scheduler = .default }
        request.prompt = positiveText
        request.negativePrompt = negativeText
        request.loras = spec.loras
        request.embeddings = spec.embeddings.isEmpty ? nil : spec.embeddings
        request.width = input.width
        request.height = input.height
        request.batchSize = input.count
        if case .number(let seed)? = invocation.inputs["seed"] { request.seed = UInt32(clamping: Int64(seed)) }
        let denoise = invocation.number("denoise") ?? 1

        let engine = try await holdEngine(invocation.runID, progress: progress)
        progress(.status("Loading \(spec.model.name)"))
        var params = try await base(invocation, engine)
        params["model"] = try await engine.modelParameters(spec)
        params["positive"] = .string(positive)
        if let negative { params["negative"] = .string(negative) }
        params["steps"] = .number(Double(request.steps))
        if let guidance = request.guidance { params["guidance"] = .number(guidance) }
        params["scheduler"] = .string(request.scheduler.rawValue)
        params["attention_slicing"] = .bool(request.estimateSettings(for: spec.model.architecture).attentionSlicing)
        if let seed = request.seed { params["seed"] = .number(Double(seed)) }
        if let control {
            guard input.worker == nil else {
                throw NodeExecutionError.message("A ControlNet guides Sample from an Empty Latent only so far, not when refining a latent.")
            }
            params["control"] = PyTorchBackend.controlParameters(control)
            request.control = control
        }
        if let worker = input.worker {
            params["latent"] = .string(worker)
            params["denoise"] = .number(denoise)
            request.strength = denoise
        } else {
            request.strength = 1
            params["width"] = .number(Double(input.width))
            params["height"] = .number(Double(input.height))
            params["count"] = .number(Double(input.count))
        }
        let result = try await engine.imageNodeCall("image_sample", .object(params), totalSteps: request.steps,
                                                    onEvent: Self.progressMapper(progress, modelName: spec.model.name))
        guard let worker = result["handle"]?.string else { throw NodeExecutionError.message("The engine didn\u{2019}t return the latent.") }
        let seed = UInt32(truncatingIfNeeded: result["seed"]?.int ?? 0)
        request.seed = seed
        context?.seeds[invocation.node.id] = seed
        let latent = LatentRef(worker: worker, width: result["width"]?.int ?? input.width, height: result["height"]?.int ?? input.height,
                               count: result["count"]?.int ?? input.count, family: spec.model.architecture, model: spec.model, request: request)
        return ["latent": .handle(store(latent: latent))]
    }

    private func decode(_ invocation: NodeInvocation, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> [String: WorkflowValue] {
        let vae = try vaeSource(invocation)
        guard case .latent(let latent)? = object(invocation.inputs["latent"]) else { throw NodeExecutionError.message("Connect a latent.") }
        guard let worker = latent.worker else {
            throw NodeExecutionError.message("This latent is still empty. Connect it through Sample before Decode.")
        }
        let engine = try await holdEngine(invocation.runID, progress: progress)
        progress(.status("Decoding"))
        let folder = invocation.outputDirectory.appendingPathComponent(invocation.node.id.rawValue.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let model: RunnableModel
        switch vae {
        case .model(let spec): model = latent.model ?? spec.model
        case .standalone(_, let file): model = latent.model ?? file
        }
        var request = latent.request ?? ImageGenerationRequest(prompt: "", width: latent.width, height: latent.height, steps: 0, guidance: nil)
        if case .standalone(let selection, _) = vae { request.vae = selection }

        var params = try await base(invocation, engine)
        params["vae"] = try await vaeParameters(vae, engine)
        params["latent"] = .string(worker)
        params["output_dir"] = .string(folder.path)
        params["file_stem"] = .string(PyTorchBackend.fileStem(prefix: "image"))
        params["vae_tiling"] = .bool(Double(latent.width * latent.height) / 1_048_576 > 1.6)
        params["family"] = ImageFamilies.adapter(for: model.architecture).workerFacts
        if let context {
            params["workflow_id"] = .string(context.workflowID.uuidString)
            params["workflow_revision"] = .number(Double(context.workflowRevision))
        }
        params["workflow_node"] = .string(invocation.node.id.rawValue.uuidString)
        params["metadata"] = Self.metadata(request, model: model)
        let started = Date()
        let result = try await engine.imageNodeCall("image_decode", .object(params), totalSteps: 1,
                                                    onEvent: Self.progressMapper(progress, modelName: model.name))
        let files = (result["images"]?.array ?? []).compactMap(\.string).map { URL(fileURLWithPath: $0) }
        guard !files.isEmpty else { throw NodeExecutionError.message("The engine didn\u{2019}t return any picture.") }

        let outcome = ImageGenerationResult(images: files, seed: request.seed ?? 0, seconds: Date().timeIntervalSince(started),
                                            peakMemoryBytes: 0)
        let record = GenerationRecord(model: model, request: request, result: outcome, estimatedMemoryBytes: 0)
        context?.produced(record)
        context?.producedFiles[invocation.node.id] = files
        return ["image": .media(files, .image)]
    }

    // MARK: Helpers

    /// Holds the engine for this run (waiting behind the current generation if needed).
    private func holdEngine(_ runID: UUID, progress: @escaping @MainActor (NodeProgress) -> Void) async throws -> any ImageNodeEngine {
        guard let engine = imageEngine else { throw NodeExecutionError.message("The image engine isn\u{2019}t available.") }
        if holding == runID { return engine }
        if queue.current != nil || queue.engineHolderName != nil { progress(.status("Waiting for the current generation to finish")) }
        waitingForEngine = runID
        defer { waitingForEngine = nil }
        if cancelRequested { throw GenerationError.cancelled }
        try await queue.acquireEngine(runID: runID, name: context?.workflowName ?? "Workflow")
        holding = runID
        return engine
    }

    private func base(_ invocation: NodeInvocation, _ engine: any ImageNodeEngine) async throws -> [String: JSONValue] {
        ["run_id": .string(invocation.runID.uuidString)]
    }

    private func addOn(_ id: String?, category: ModelCategory, node: String) throws -> RunnableModel {
        guard let id, !id.isEmpty else { throw NodeExecutionError.message("Choose \(category.phrase).") }
        guard let model = resolveAny(id) else {
            throw NodeExecutionError.message("The chosen \(category.title.lowercased()) isn\u{2019}t installed any more. Choose another in \(node).")
        }
        guard model.profile.category == category else {
            throw NodeExecutionError.message("\(model.name) is \(model.profile.category.phrase), not \(category.phrase).")
        }
        return model
    }

    private func resolveAny(_ id: String) -> RunnableModel? { resolveModel(id) }

    private func vaeSource(_ invocation: NodeInvocation) throws -> VAESource {
        guard case .vae(let source)? = object(invocation.inputs["vae"]) else { throw NodeExecutionError.message("Connect a VAE.") }
        return source
    }

    private func vaeParameters(_ source: VAESource, _ engine: any ImageNodeEngine) async throws -> JSONValue {
        switch source {
        case .model(let spec): return ["model": try await engine.modelParameters(ModelSpec(model: spec.model))]
        case .standalone(let selection, _): return ["standalone": try await engine.vaeParameters(selection)]
        }
    }

    static func family(of source: VAESource) -> ModelArchitecture {
        switch source {
        case .model(let spec): return spec.model.architecture
        case .standalone(let selection, _): return selection.architecture
        }
    }

    static func checkFineNodes(_ model: RunnableModel) throws {
        guard ImageFamilies.adapter(for: model.architecture).supportsFineNodes else {
            throw NodeExecutionError.message(fineNodesMessage(model.name, model.architecture))
        }
    }

    static func fineNodesMessage(_ name: String, _ architecture: ModelArchitecture) -> String {
        let families = ImageFamilies.fineNodeFamilies.map(\.title).joined(separator: ", ")
        return "Fine-grained nodes support \(families) models so far, and \(name) is \(architecture.title). Use Text to Image for it."
    }

    /// Sizes snap to whole latent pixels.
    static func snapped(_ value: Double) -> Int { max(64, Int((value / 8).rounded()) * 8) }

    static func metadata(_ request: ImageGenerationRequest, model: RunnableModel) -> JSONValue {
        var fields: [String: JSONValue] = [
            "model": .string(model.name), "prompt": .string(request.prompt), "negative_prompt": .string(request.negativePrompt),
            "width": .number(Double(request.width)), "height": .number(Double(request.height)),
            "steps": .number(Double(request.steps)), "scheduler": .string(request.scheduler.rawValue),
            "loras": .array(request.loras.map { ["name": .string($0.name), "weight": .number($0.weight)] }),
            "pipeline": "fine-grained nodes",
        ]
        if let guidance = request.guidance { fields["guidance"] = .number(guidance) }
        if let seed = request.seed { fields["seed"] = .number(Double(seed)) }
        if request.strength < 1 { fields["denoise"] = .number(request.strength) }
        return .object(fields)
    }
}
