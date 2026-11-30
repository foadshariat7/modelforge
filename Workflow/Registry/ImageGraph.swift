import Foundation

/// Builds image workflows from fine-grained nodes (Phase 5): the templates (SDXL Base + Refiner,
/// High-Resolution Second Pass, Custom VAE) and "Open as Workflow" use it, so a picture's settings
/// become a graph that makes it again.
nonisolated struct ImageGraph: Sendable {
    var name = "Text to Image (Fine-Grained)"
    /// Installed model ids; nil leaves the choice to the person (templates).
    var model: String?
    var prompt = "a lighthouse on a cliff at dusk, oil painting"
    var negative = ""
    var width = 1024
    var height = 1024
    var count = 1
    /// Nil keeps the model's recommended value.
    var steps: Int?
    var guidance: Double?
    var sampler: ImageScheduler = .default
    var seed: UInt32?
    var loras: [(id: String, weight: Double)] = []
    var vae: String?
    var useCustomVAE = false
    var embeddings: [String] = []
    /// A second pass at this scale (High-Resolution Second Pass).
    var hiresFactor: Double?
    var hiresDenoise = 0.55
    /// SDXL refiner model id, when refining (`useRefiner` without an id leaves the choice open).
    var refiner: String?
    var useRefiner = false
    var refinerDenoise = 0.3
    /// A ControlNet guiding the first Sample (from an Empty Latent).
    var controlNet: String?
    var guideImage: String?
    var controlStrength = 1.0
    var controlEdges = true
    /// Image to image: start from this picture.
    var startImage: String?
    var strength = 0.6

    /// A workflow that makes this picture again (Open as Workflow): fine-grained nodes when the
    /// family has them, otherwise the Text to Image or Image to Image node with the same settings.
    static func workflow(for request: ImageGenerationRequest, model: RunnableModel, name: String) -> WorkflowDocument {
        guard ImageFamilies.adapter(for: model.architecture).supportsFineNodes else {
            return coarse(for: request, model: model, name: name)
        }
        var graph = ImageGraph(name: name)
        graph.model = model.id
        graph.prompt = request.prompt
        graph.negative = request.negativePrompt
        graph.width = request.width
        graph.height = request.height
        graph.count = request.batchSize
        graph.steps = request.steps
        graph.guidance = request.guidance
        graph.sampler = request.scheduler
        graph.seed = request.seed
        graph.loras = request.loras.map { ($0.id, $0.weight) }
        if let vae = request.vae {
            graph.useCustomVAE = true
            graph.vae = vae.id
        }
        graph.embeddings = (request.embeddings ?? []).map(\.id)
        if let control = request.control {
            graph.controlNet = control.id
            graph.guideImage = control.image.path
            graph.controlStrength = control.strength
            graph.controlEdges = control.detectEdges
        }
        if let image = request.initImage {
            graph.startImage = image.path
            graph.strength = request.strength
        }
        return graph.document()
    }

    /// The same settings on the all-in-one nodes (families without fine-grained nodes).
    static func coarse(for request: ImageGenerationRequest, model: RunnableModel, name: String) -> WorkflowDocument {
        var document = WorkflowDocument(name: name)
        let registry = NodeRegistry.builtIn
        func add(_ type: NodeTypeID, _ x: Double, _ y: Double, _ parameters: [String: ParameterValue] = [:]) -> NodeID {
            let id = document.addNode(type, at: CanvasPoint(x: x, y: y), registry: registry)
            for (key, value) in parameters { document.setParameter(key, of: id, to: value) }
            return id
        }
        func link(_ from: NodeID, _ out: String, _ to: NodeID, _ input: String) {
            _ = try? document.connect(from: PortRef(node: from, port: out), to: PortRef(node: to, port: input), registry: registry)
        }
        let loader = add(BuiltInNodes.loadModel, 0, 0, ["model": .string(model.id)])
        var modelOut = loader
        for (index, lora) in request.loras.enumerated() {
            let node = add(BuiltInNodes.applyLoRA, 300, Double(index) * 140, ["lora": .string(lora.id), "weight": .number(lora.weight)])
            link(modelOut, "model", node, "model")
            modelOut = node
        }
        let prompt = add(BuiltInNodes.prompt, 0, 300, ["text": .string(request.prompt)])
        var parameters: [String: ParameterValue] = ["steps": .number(Double(request.steps))]
        if let guidance = request.guidance { parameters["guidance"] = .number(guidance) }
        let generate: NodeID
        if let image = request.initImage {
            parameters["strength"] = .number(request.strength)
            generate = add(BuiltInNodes.imageToImage, 600, 120, parameters)
            let start = add(BuiltInNodes.loadImage, 300, 460, ["file": .asset(AssetReference(kind: .image, path: image.path))])
            link(start, "image", generate, "image")
        } else {
            parameters["width"] = .number(Double(request.width))
            parameters["height"] = .number(Double(request.height))
            parameters["count"] = .number(Double(request.batchSize))
            generate = add(BuiltInNodes.textToImage, 600, 120, parameters)
        }
        link(modelOut, "model", generate, "model")
        link(prompt, "text", generate, "prompt")
        if !request.negativePrompt.isEmpty {
            let negative = add(BuiltInNodes.prompt, 0, 460, ["text": .string(request.negativePrompt)])
            link(negative, "text", generate, "negative")
        }
        if let seed = request.seed {
            let node = add(BuiltInNodes.seed, 300, 620, ["seed": .number(Double(seed))])
            link(node, "seed", generate, "seed")
        }
        let save = add(BuiltInNodes.saveImage, 900, 120)
        link(generate, "image", save, "image")
        return document
    }

    func document() -> WorkflowDocument {
        var document = WorkflowDocument(name: name)
        let registry = NodeRegistry.builtIn
        func add(_ type: NodeTypeID, _ x: Double, _ y: Double, _ parameters: [String: ParameterValue] = [:]) -> NodeID {
            let id = document.addNode(type, at: CanvasPoint(x: x, y: y), registry: registry)
            for (key, value) in parameters { document.setParameter(key, of: id, to: value) }
            return id
        }
        func link(_ from: NodeID, _ out: String, _ to: NodeID, _ input: String) {
            _ = try? document.connect(from: PortRef(node: from, port: out), to: PortRef(node: to, port: input), registry: registry)
        }

        // Column 1: model, LoRAs, embeddings, prompts.
        let loader = add(BuiltInNodes.loadModel, 0, 0, model.map { ["model": .string($0)] } ?? [:])
        var modelOut = (loader, "model")
        for (index, lora) in loras.enumerated() {
            let node = add(BuiltInNodes.applyLoRA, 300, Double(index) * 140, ["lora": .string(lora.id), "weight": .number(lora.weight)])
            link(modelOut.0, modelOut.1, node, "model")
            modelOut = (node, "model")
        }
        var encoderOut = (loader, "textEncoder")
        for (index, embedding) in embeddings.enumerated() {
            let node = add(ImageNodes.loadEmbedding, 300, 260 + Double(index) * 140, ["embedding": .string(embedding)])
            link(encoderOut.0, encoderOut.1, node, "textEncoder")
            encoderOut = (node, "textEncoder")
        }
        let promptText = add(BuiltInNodes.prompt, 0, 300, ["text": .string(prompt)])
        let positive = add(ImageNodes.encodePrompt, 600, 160)
        link(encoderOut.0, encoderOut.1, positive, "textEncoder")
        link(promptText, "text", positive, "text")
        var negativeNode: NodeID?
        if !negative.isEmpty {
            let text = add(BuiltInNodes.prompt, 0, 460, ["text": .string(negative)])
            let node = add(ImageNodes.encodePrompt, 600, 300)
            link(encoderOut.0, encoderOut.1, node, "textEncoder")
            link(text, "text", node, "text")
            negativeNode = node
        }
        var seedNode: NodeID?
        if let seed { seedNode = add(BuiltInNodes.seed, 600, 440, ["seed": .number(Double(seed))]) }

        // Column 2: the starting latent.
        let latentStart: (NodeID, String)
        var vaeOut = (loader, "vae")
        if useCustomVAE {
            let node = add(ImageNodes.loadVAE, 600, -140, vae.map { ["vae": .string($0)] } ?? [:])
            vaeOut = (node, "vae")
        }
        if let startImage {
            let image = add(BuiltInNodes.loadImage, 300, 600, ["file": .asset(AssetReference(kind: .image, path: startImage))])
            let encode = add(ImageNodes.encodeImage, 600, 580)
            link(vaeOut.0, vaeOut.1, encode, "vae")
            link(image, "image", encode, "image")
            latentStart = (encode, "latent")
        } else {
            let empty = add(ImageNodes.emptyLatent, 600, 580, ["width": .number(Double(width)), "height": .number(Double(height)),
                                                               "count": .number(Double(count))])
            latentStart = (empty, "latent")
        }

        // Column 3: Sample.
        func sampleNode(_ x: Double, _ y: Double, model: (NodeID, String), positive: NodeID, negative: NodeID?,
                        latent: (NodeID, String), denoise: Double, recommended: Bool) -> NodeID {
            var parameters: [String: ParameterValue] = ["sampler": .string(sampler.title), "denoise": .number(denoise)]
            if recommended {
                if let steps { parameters["steps"] = .number(Double(steps)) }
                if let guidance { parameters["guidance"] = .number(guidance) }
            }
            let node = add(ImageNodes.sample, x, y, parameters)
            link(model.0, model.1, node, "model")
            link(positive, "conditioning", node, "positive")
            if let negative { link(negative, "conditioning", node, "negative") }
            link(latent.0, latent.1, node, "latent")
            if let seedNode { link(seedNode, "seed", node, "seed") }
            return node
        }
        var guided = positive
        if let controlNet, let guideImage, startImage == nil {
            let image = add(BuiltInNodes.loadImage, 300, 760, ["file": .asset(AssetReference(kind: .image, path: guideImage))])
            let apply = add(ImageNodes.applyControlNet, 600, 760, ["controlnet": .string(controlNet), "strength": .number(controlStrength),
                                                                   "edges": .bool(controlEdges)])
            link(positive, "conditioning", apply, "conditioning")
            link(image, "image", apply, "image")
            guided = apply
        }
        var latentOut = (sampleNode(900, 160, model: modelOut, positive: guided, negative: negativeNode, latent: latentStart,
                                    denoise: startImage == nil ? 1 : strength, recommended: true), "latent")

        // Optional second pass at a larger size.
        if let hiresFactor {
            let upscale = add(ImageNodes.upscaleLatent, 1200, 0, ["factor": .number(hiresFactor)])
            link(latentOut.0, latentOut.1, upscale, "latent")
            latentOut = (sampleNode(1500, 160, model: modelOut, positive: positive, negative: negativeNode, latent: (upscale, "latent"),
                                    denoise: hiresDenoise, recommended: true), "latent")
        }

        // Optional SDXL refiner: its own model and text encoder.
        if useRefiner {
            let refinerLoader = add(BuiltInNodes.loadModel, 1200, -260, refiner.map { ["model": .string($0)] } ?? [:])
            let refinerPositive = add(ImageNodes.encodePrompt, 1500, -260)
            link(refinerLoader, "textEncoder", refinerPositive, "textEncoder")
            link(promptText, "text", refinerPositive, "text")
            latentOut = (sampleNode(1800, 160, model: (refinerLoader, "model"), positive: refinerPositive, negative: nil, latent: latentOut,
                                    denoise: refinerDenoise, recommended: false), "latent")
            if !useCustomVAE { vaeOut = (refinerLoader, "vae") }
        }

        // Last column: Decode and Save.
        let x = 2100.0
        let decode = add(ImageNodes.decode, x, 160)
        link(vaeOut.0, vaeOut.1, decode, "vae")
        link(latentOut.0, latentOut.1, decode, "latent")
        let save = add(BuiltInNodes.saveImage, x + 300, 160)
        link(decode, "image", save, "image")
        return document
    }
}
