import Foundation

/// Fine-grained image nodes (Phase 5): the stages of a picture as separate steps, so graphs can
/// do what one Text to Image node can't (SDXL base → refiner, a high-resolution second pass, a
/// different VAE, one encoded prompt for several samplers). They run on the engine's object
/// store: encoded prompts and latents stay in the engine, and only handles travel the graph.
///
/// They support the families whose adapter allows fine nodes (`ImageFamilies.fineNodeFamilies`:
/// SD 1.5, SD 2.x and SDXL so far). The coarse nodes stay for every family.
nonisolated enum ImageNodes {
    static let loadVAE: NodeTypeID = "image.loadVAE"
    static let loadEmbedding: NodeTypeID = "image.loadEmbedding"
    static let encodePrompt: NodeTypeID = "image.encodePrompt"
    static let emptyLatent: NodeTypeID = "image.emptyLatent"
    static let sample: NodeTypeID = "image.sample"
    static let decode: NodeTypeID = "image.decode"
    static let encodeImage: NodeTypeID = "image.encodeImage"
    static let upscaleLatent: NodeTypeID = "image.upscaleLatent"
    static let applyControlNet: NodeTypeID = "image.applyControlNet"

    /// Nodes that talk to the engine's object store.
    static let engineTypes: Set<NodeTypeID> = [loadVAE, loadEmbedding, encodePrompt, emptyLatent, sample, decode, encodeImage, upscaleLatent,
                                                applyControlNet]
    /// Nodes that make the run hold the engine (they call the worker).
    static let workerTypes: Set<NodeTypeID> = [encodePrompt, sample, decode, encodeImage, upscaleLatent]

    static var all: [NodeDefinition] {
        [loadVAENode, loadEmbeddingNode, encodePromptNode, emptyLatentNode, sampleNode, decodeNode, encodeImageNode, upscaleLatentNode,
         applyControlNetNode]
    }

    /// Sampler names as shown in the inspector, in `ImageScheduler` order.
    static let samplerChoices = ImageScheduler.allCases.map(\.title)

    static func scheduler(named title: String?) -> ImageScheduler {
        ImageScheduler.allCases.first { $0.title == title } ?? .default
    }

    static let loadVAENode = NodeDefinition(
        id: loadVAE, displayName: "Load VAE", category: .model,
        summary: "A standalone VAE from your Library, to decode pictures instead of the model\u{2019}s own VAE.",
        outputs: [PortDefinition("vae", "VAE", .vae)],
        parameters: [ParameterDefinition(id: "vae", name: "VAE", kind: .component(.vae), defaultValue: nil)],
        execution: ExecutionTraits(lane: .gpu))

    static let loadEmbeddingNode = NodeDefinition(
        id: loadEmbedding, displayName: "Load Embedding", category: .model,
        summary: "Adds a textual-inversion embedding to a text encoder. Use its word in a prompt to bring it in.",
        inputs: [PortDefinition("textEncoder", "Text Encoder", .textEncoder)],
        outputs: [PortDefinition("textEncoder", "Text Encoder", .textEncoder)],
        parameters: [ParameterDefinition(id: "embedding", name: "Embedding", kind: .component(.embedding), defaultValue: nil)],
        execution: ExecutionTraits(lane: .gpu))

    static let encodePromptNode = NodeDefinition(
        id: encodePrompt, displayName: "Encode Prompt", category: .processing,
        summary: "Turns a prompt into conditioning for Sample. Encode what to avoid with a second Encode Prompt.",
        inputs: [PortDefinition("textEncoder", "Text Encoder", .textEncoder), PortDefinition("text", "Text", .string)],
        outputs: [PortDefinition("conditioning", "Conditioning", .conditioning)],
        execution: ExecutionTraits(lane: .gpu))

    static let emptyLatentNode = NodeDefinition(
        id: emptyLatent, displayName: "Empty Latent", category: .processing,
        summary: "The size and number of pictures Sample starts from (noise).",
        outputs: [PortDefinition("latent", "Latent", .latent)],
        parameters: [
            ParameterDefinition(id: "width", name: "Width", kind: .number(min: 64, max: 4096, step: 8, integer: true), defaultValue: .number(1024)),
            ParameterDefinition(id: "height", name: "Height", kind: .number(min: 64, max: 4096, step: 8, integer: true), defaultValue: .number(1024)),
            ParameterDefinition(id: "count", name: "Images", kind: .number(min: 1, max: 4, step: 1, integer: true), defaultValue: .number(1)),
        ],
        execution: ExecutionTraits(lane: .local))

    static let sampleNode = NodeDefinition(
        id: sample, displayName: "Sample", category: .generation,
        summary: "Denoises a latent with a model, guided by conditioning. With Denoise below 1 it refines the latent it\u{2019}s given.",
        inputs: [PortDefinition("model", "Model", .model),
                 PortDefinition("positive", "Prompt", .conditioning),
                 PortDefinition("negative", "Avoid", .conditioning, optional: true),
                 PortDefinition("latent", "Latent", .latent),
                 PortDefinition("seed", "Seed", .number, optional: true, help: "Unconnected: a new random seed each run.")],
        outputs: [PortDefinition("latent", "Latent", .latent)],
        parameters: [
            ParameterDefinition(id: "steps", name: "Steps", kind: .number(min: 1, max: 200, step: 1, integer: true), defaultValue: .number(25),
                                help: "More steps add detail but take longer."),
            ParameterDefinition(id: "guidance", name: "Guidance", kind: .number(min: 0, max: 20, step: 0.5, integer: false), defaultValue: .number(7),
                                help: "Higher values follow the prompt more literally."),
            ParameterDefinition(id: "sampler", name: "Sampler", kind: .choice(samplerChoices), defaultValue: .string(ImageScheduler.default.title)),
            ParameterDefinition(id: "denoise", name: "Denoise", kind: .number(min: 0.05, max: 1, step: 0.05, integer: false), defaultValue: .number(1),
                                help: "1 starts from noise. Lower values keep more of the latent it\u{2019}s given (for refiners and second passes)."),
        ],
        execution: ExecutionTraits(lane: .gpu, isDeterministic: true), requiredMedia: .image)

    static let decodeNode = NodeDefinition(
        id: decode, displayName: "Decode", category: .processing,
        summary: "Turns a latent into pictures with a VAE.",
        inputs: [PortDefinition("vae", "VAE", .vae), PortDefinition("latent", "Latent", .latent)],
        outputs: [PortDefinition("image", "Image", .image)],
        execution: ExecutionTraits(lane: .gpu))

    static let encodeImageNode = NodeDefinition(
        id: encodeImage, displayName: "Encode Image", category: .processing,
        summary: "Turns a picture into a latent, for Sample to refine (image to image).",
        inputs: [PortDefinition("vae", "VAE", .vae), PortDefinition("image", "Image", .image)],
        outputs: [PortDefinition("latent", "Latent", .latent)],
        execution: ExecutionTraits(lane: .gpu))

    static let applyControlNetNode = NodeDefinition(
        id: applyControlNet, displayName: "Apply ControlNet", category: .processing,
        summary: "Makes Sample follow a guide picture, such as its outlines with a Canny ControlNet. Sample must start from an Empty Latent.",
        inputs: [PortDefinition("conditioning", "Prompt", .conditioning), PortDefinition("image", "Guide Image", .image)],
        outputs: [PortDefinition("conditioning", "Prompt", .conditioning)],
        parameters: [
            ParameterDefinition(id: "controlnet", name: "ControlNet", kind: .component(.controlNet), defaultValue: nil),
            ParameterDefinition(id: "strength", name: "Strength", kind: .number(min: 0, max: 2, step: 0.05, integer: false), defaultValue: .number(1),
                                help: "How closely the picture follows the guide."),
            ParameterDefinition(id: "edges", name: "Find edges first (Canny)", kind: .toggle, defaultValue: .bool(true),
                                help: "On for Canny ControlNets with an ordinary picture. Off when the guide is already an edge map."),
        ],
        execution: ExecutionTraits(lane: .gpu))

    static let upscaleLatentNode = NodeDefinition(
        id: upscaleLatent, displayName: "Upscale Latent", category: .processing,
        summary: "Enlarges a latent for a high-resolution second pass. Follow it with Sample at Denoise about 0.55 (lower keeps more of the first picture but can look soft).",
        inputs: [PortDefinition("latent", "Latent", .latent)],
        outputs: [PortDefinition("latent", "Latent", .latent)],
        parameters: [
            ParameterDefinition(id: "factor", name: "Factor", kind: .number(min: 1, max: 4, step: 0.25, integer: false), defaultValue: .number(1.5)),
            ParameterDefinition(id: "method", name: "Method", kind: .choice(["bilinear", "nearest"]), defaultValue: .string("bilinear")),
        ],
        execution: ExecutionTraits(lane: .gpu))
}
