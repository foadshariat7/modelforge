import Foundation

/// The first built-in node set. Generation nodes are deliberately coarse: each one runs a whole
/// pipeline through the existing engine, exactly as the Image, Video and Audio workspaces do.
/// Fine-grained image nodes (Encode Prompt, Sample, Decode…) are in `ImageNodes` (Phase 5).
nonisolated enum BuiltInNodes {
    // MARK: Identifiers

    static let prompt: NodeTypeID = "core.prompt"
    static let number: NodeTypeID = "core.number"
    static let boolean: NodeTypeID = "core.boolean"
    static let seed: NodeTypeID = "core.seed"
    static let loadImage: NodeTypeID = "core.loadImage"
    static let loadVideo: NodeTypeID = "core.loadVideo"
    static let loadAudio: NodeTypeID = "core.loadAudio"
    static let loadModel: NodeTypeID = "core.loadModel"
    static let applyLoRA: NodeTypeID = "core.applyLoRA"
    static let textToImage: NodeTypeID = "core.textToImage"
    static let imageToImage: NodeTypeID = "core.imageToImage"
    static let textToVideo: NodeTypeID = "core.textToVideo"
    static let imageToVideo: NodeTypeID = "core.imageToVideo"
    static let textToAudio: NodeTypeID = "core.textToAudio"
    static let saveImage: NodeTypeID = "core.saveImage"
    static let saveVideo: NodeTypeID = "core.saveVideo"
    static let saveAudio: NodeTypeID = "core.saveAudio"
    static let previewImage: NodeTypeID = "core.previewImage"
    static let joinText: NodeTypeID = "core.joinText"
    static let math: NodeTypeID = "core.math"
    // Phase 6: video to video and video exports.
    static let videoToVideo: NodeTypeID = "core.videoToVideo"
    static let exportGIF: NodeTypeID = "core.exportGIF"
    static let extractFrames: NodeTypeID = "core.extractFrames"

    static var all: [NodeDefinition] {
        [promptNode, numberNode, booleanNode, seedNode, loadMediaNode(loadImage, "Load Image", .image),
         loadMediaNode(loadVideo, "Load Video", .video), loadMediaNode(loadAudio, "Load Audio", .audio),
         loadModelNode, applyLoRANode,
         textToImageNode, imageToImageNode, textToVideoNode, imageToVideoNode, videoToVideoNode, textToAudioNode,
         saveNode(saveImage, "Save Image", .image), saveNode(saveVideo, "Save Video", .video), saveNode(saveAudio, "Save Audio", .audio),
         exportGIFNode, extractFramesNode, previewImageNode, joinTextNode, mathNode]
    }

    // MARK: Inputs

    static let promptNode = NodeDefinition(
        id: prompt, displayName: "Prompt", category: .input,
        summary: "Text you type, such as a description of the picture or video.",
        outputs: [PortDefinition("text", "Text", .string)],
        parameters: [ParameterDefinition(id: "text", name: "Text", kind: .text(multiline: true), defaultValue: .string(""))],
        execution: ExecutionTraits(lane: .local))

    static let numberNode = NodeDefinition(
        id: number, displayName: "Number", category: .input, summary: "A number to feed other nodes.",
        outputs: [PortDefinition("value", "Value", .number)],
        parameters: [ParameterDefinition(id: "value", name: "Value", kind: .number(min: nil, max: nil, step: nil, integer: false),
                                         defaultValue: .number(0))],
        execution: ExecutionTraits(lane: .local))

    static let booleanNode = NodeDefinition(
        id: boolean, displayName: "Yes/No", category: .input, summary: "A switch to feed other nodes.",
        outputs: [PortDefinition("value", "Value", .boolean)],
        parameters: [ParameterDefinition(id: "value", name: "Value", kind: .toggle, defaultValue: .bool(false))],
        execution: ExecutionTraits(lane: .local))

    static let seedNode = NodeDefinition(
        id: seed, displayName: "Seed", category: .input,
        summary: "A seed shared by several generation nodes. The same seed and settings give the same result.",
        outputs: [PortDefinition("seed", "Seed", .number)],
        parameters: [ParameterDefinition(id: "seed", name: "Seed", kind: .seed, defaultValue: nil, isRequired: false,
                                         help: "Leave empty for a new random seed on every run.")],
        execution: ExecutionTraits(lane: .local, isDeterministic: false))

    static func loadMediaNode(_ id: NodeTypeID, _ name: String, _ kind: AssetReference.Kind) -> NodeDefinition {
        let port: PortType = kind == .image ? .image : kind == .video ? .video : .audio
        return NodeDefinition(
            id: id, displayName: name, category: .input, summary: "A \(kind.rawValue) file from this Mac.",
            outputs: [PortDefinition(kind.rawValue, port.title, port)],
            parameters: [ParameterDefinition(id: "file", name: "File", kind: .asset(kind), defaultValue: nil)],
            execution: ExecutionTraits(lane: .io))
    }

    // MARK: Models

    static let loadModelNode = NodeDefinition(
        id: loadModel, displayName: "Load Model", category: .model,
        summary: "An installed model from your Library. It is loaded into memory when the workflow runs. Its text encoder and VAE feed the fine-grained image nodes.",
        outputs: [PortDefinition("model", "Model", .model),
                  PortDefinition("textEncoder", "Text Encoder", .textEncoder),
                  PortDefinition("vae", "VAE", .vae)],
        parameters: [ParameterDefinition(id: "model", name: "Model", kind: .model(media: nil, lora: false), defaultValue: nil)],
        execution: ExecutionTraits(lane: .gpu))

    static let applyLoRANode = NodeDefinition(
        id: applyLoRA, displayName: "Apply LoRA", category: .model,
        summary: "Adds a style or subject LoRA to a model. Chain several to combine them.",
        inputs: [PortDefinition("model", "Model", .model)],
        outputs: [PortDefinition("model", "Model", .model)],
        parameters: [ParameterDefinition(id: "lora", name: "LoRA", kind: .model(media: nil, lora: true), defaultValue: nil),
                     ParameterDefinition(id: "weight", name: "Weight", kind: .number(min: -1, max: 2, step: 0.05, integer: false),
                                         defaultValue: .number(1), help: "How strongly the LoRA changes the result.")],
        execution: ExecutionTraits(lane: .gpu))

    // MARK: Generation

    private static let steps = ParameterDefinition(
        id: "steps", name: "Steps", kind: .number(min: 1, max: 200, step: 1, integer: true), defaultValue: .number(25),
        help: "More steps add detail but take longer.")
    private static let guidance = ParameterDefinition(
        id: "guidance", name: "Guidance", kind: .number(min: 0, max: 20, step: 0.5, integer: false), defaultValue: .number(7),
        help: "Higher values follow the prompt more literally.")
    private static let width = ParameterDefinition(
        id: "width", name: "Width", kind: .number(min: 64, max: 4096, step: 8, integer: true), defaultValue: .number(1024))
    private static let height = ParameterDefinition(
        id: "height", name: "Height", kind: .number(min: 64, max: 4096, step: 8, integer: true), defaultValue: .number(1024))

    private static func generationInputs(_ extra: [PortDefinition] = []) -> [PortDefinition] {
        [PortDefinition("model", "Model", .model), PortDefinition("prompt", "Prompt", .string)] + extra + [
            PortDefinition("negative", "Avoid", .string, optional: true),
            PortDefinition("seed", "Seed", .number, optional: true, help: "Unconnected: a new random seed each run."),
        ]
    }

    static let textToImageNode = NodeDefinition(
        id: textToImage, displayName: "Text to Image", category: .generation,
        summary: "Makes pictures from a prompt with an image model.",
        inputs: generationInputs(), outputs: [PortDefinition("image", "Image", .image)],
        parameters: [width, height, steps, guidance,
                     ParameterDefinition(id: "count", name: "Images", kind: .number(min: 1, max: 4, step: 1, integer: true), defaultValue: .number(1))],
        execution: ExecutionTraits(lane: .gpu, isDeterministic: true), requiredMedia: .image)

    static let imageToImageNode = NodeDefinition(
        id: imageToImage, displayName: "Image to Image", category: .generation,
        summary: "Makes a variation of a picture, guided by a prompt.",
        inputs: generationInputs([PortDefinition("image", "Start Image", .image)]), outputs: [PortDefinition("image", "Image", .image)],
        parameters: [steps, guidance,
                     ParameterDefinition(id: "strength", name: "Strength", kind: .number(min: 0.05, max: 1, step: 0.05, integer: false),
                                         defaultValue: .number(0.6), help: "How much the result may differ from the start image.")],
        execution: ExecutionTraits(lane: .gpu), requiredMedia: .image)

    private static let frames = ParameterDefinition(
        id: "frames", name: "Frames", kind: .number(min: 1, max: 1000, step: 1, integer: true), defaultValue: .number(49),
        help: "Each model makes frames in its own step size; the value is adjusted to the nearest valid count.")

    static let textToVideoNode = NodeDefinition(
        id: textToVideo, displayName: "Text to Video", category: .generation,
        summary: "Makes a video clip from a scene description with a video model.",
        inputs: generationInputs(), outputs: [PortDefinition("video", "Video", .video)],
        parameters: [width.with(default: 848), height.with(default: 480), frames, steps, guidance.with(default: 5)],
        execution: ExecutionTraits(lane: .gpu), requiredMedia: .video, requiredTask: .textToVideo)

    static let imageToVideoNode = NodeDefinition(
        id: imageToVideo, displayName: "Image to Video", category: .generation,
        summary: "Animates a picture: the clip starts from the start image.",
        inputs: generationInputs([PortDefinition("image", "Start Image", .image)]), outputs: [PortDefinition("video", "Video", .video)],
        parameters: [frames, steps, guidance.with(default: 5)],
        execution: ExecutionTraits(lane: .gpu), requiredMedia: .video, requiredTask: .imageToVideo)

    static let videoToVideoNode = NodeDefinition(
        id: videoToVideo, displayName: "Video to Video", category: .generation,
        summary: "Restyles a clip: the description says what it should become (Wan 2.1 and LTX-Video 0.9.5 or later).",
        inputs: generationInputs([PortDefinition("video", "Source Video", .video)]), outputs: [PortDefinition("video", "Video", .video)],
        parameters: [frames, steps, guidance.with(default: 5),
                     ParameterDefinition(id: "strength", name: "Change", kind: .number(min: 0.1, max: 1, step: 0.05, integer: false),
                                         defaultValue: .number(0.7), help: "How much the result may differ from the source clip.")],
        execution: ExecutionTraits(lane: .gpu), requiredMedia: .video)

    static let textToAudioNode = NodeDefinition(
        id: textToAudio, displayName: "Text to Audio", category: .generation,
        summary: "Makes music or sound from a description with an audio model.",
        inputs: generationInputs(), outputs: [PortDefinition("audio", "Audio", .audio)],
        parameters: [ParameterDefinition(id: "duration", name: "Duration (s)", kind: .number(min: 1, max: 600, step: 1, integer: true),
                                         defaultValue: .number(10)), guidance.with(default: 3)],
        execution: ExecutionTraits(lane: .gpu), requiredMedia: .audio)

    // MARK: Outputs

    static func saveNode(_ id: NodeTypeID, _ name: String, _ type: PortType) -> NodeDefinition {
        NodeDefinition(
            id: id, displayName: name, category: .output,
            summary: "Keeps the result in the Gallery with the settings that made it.",
            inputs: [PortDefinition(type.rawValue, type.title, type)],
            parameters: [ParameterDefinition(id: "prefix", name: "Name prefix", kind: .text(multiline: false),
                                             defaultValue: .string(""), isRequired: false)],
            execution: ExecutionTraits(lane: .io, isOutput: true))
    }

    static let exportGIFNode = NodeDefinition(
        id: exportGIF, displayName: "Export GIF", category: .output,
        summary: "Saves a looping GIF of the clip in the Gallery folder\u{2019}s Exports folder. The clip itself is unchanged.",
        inputs: [PortDefinition("video", "Video", .video)],
        parameters: [ParameterDefinition(id: "width", name: "Width", kind: .number(min: 64, max: 1280, step: 16, integer: true), defaultValue: .number(480)),
                     ParameterDefinition(id: "fps", name: "Frames per second", kind: .number(min: 4, max: 30, step: 1, integer: true), defaultValue: .number(12))],
        execution: ExecutionTraits(lane: .io, isOutput: true))

    static let extractFramesNode = NodeDefinition(
        id: extractFrames, displayName: "Extract Frames", category: .output,
        summary: "Saves the clip\u{2019}s frames as PNG files in a folder in the Gallery folder\u{2019}s Exports folder.",
        inputs: [PortDefinition("video", "Video", .video)],
        parameters: [ParameterDefinition(id: "every", name: "Every nth frame", kind: .number(min: 1, max: 120, step: 1, integer: true), defaultValue: .number(1))],
        execution: ExecutionTraits(lane: .io, isOutput: true))

    static let previewImageNode = NodeDefinition(
        id: previewImage, displayName: "Preview Image", category: .output,
        summary: "Shows the image on the canvas without adding it to the Gallery.",
        inputs: [PortDefinition("image", "Image", .image)],
        execution: ExecutionTraits(lane: .local, isOutput: true))

    // MARK: Utilities

    static let joinTextNode = NodeDefinition(
        id: joinText, displayName: "Join Text", category: .utility, summary: "Joins two texts, e.g. a style onto a subject.",
        inputs: [PortDefinition("a", "First", .string), PortDefinition("b", "Second", .string)],
        outputs: [PortDefinition("text", "Text", .string)],
        parameters: [ParameterDefinition(id: "separator", name: "Separator", kind: .text(multiline: false), defaultValue: .string(", "),
                                         isRequired: false)],
        execution: ExecutionTraits(lane: .local))

    static let mathNode = NodeDefinition(
        id: math, displayName: "Math", category: .utility, summary: "Adds, subtracts, multiplies or divides two numbers.",
        inputs: [PortDefinition("a", "A", .number), PortDefinition("b", "B", .number)],
        outputs: [PortDefinition("result", "Result", .number)],
        parameters: [ParameterDefinition(id: "operation", name: "Operation", kind: .choice(["add", "subtract", "multiply", "divide"]),
                                         defaultValue: .string("add"))],
        execution: ExecutionTraits(lane: .local))
}

nonisolated extension ParameterDefinition {
    func with(default value: Double) -> ParameterDefinition {
        var copy = self
        copy.defaultValue = .number(value)
        return copy
    }
}
