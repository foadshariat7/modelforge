import Foundation

/// Starter workflows: small, readable graphs made of the regular nodes. A template has no model
/// chosen, so it never assumes what is installed; the Load Model node asks for one.
nonisolated enum WorkflowTemplate: String, CaseIterable, Identifiable, Sendable {
    case textToImage, imageToImage, textToVideo, imageToVideo, textToAudio
    /// Fine-grained image graphs (Phase 5).
    case sdxlRefiner, hiresFix, customVAE

    var id: String { rawValue }

    var title: String {
        switch self {
        case .textToImage: return "Text to Image"
        case .imageToImage: return "Image to Image"
        case .textToVideo: return "Text to Video"
        case .imageToVideo: return "Image to Video"
        case .textToAudio: return "Text to Audio"
        case .sdxlRefiner: return "SDXL Base + Refiner"
        case .hiresFix: return "High-Resolution Second Pass"
        case .customVAE: return "Text to Image with a Custom VAE"
        }
    }

    /// Templates made of fine-grained nodes (SD 1.5, SD 2.x and SDXL).
    var isFineGrained: Bool { [.sdxlRefiner, .hiresFix, .customVAE].contains(self) }

    var summary: String {
        switch self {
        case .textToImage: return "A prompt and an image model make pictures."
        case .imageToImage: return "A start image and a prompt make a variation."
        case .textToVideo: return "A scene description and a video model make a clip."
        case .imageToVideo: return "A picture is animated into a clip."
        case .textToAudio: return "A description and an audio model make music or sound."
        case .sdxlRefiner: return "SDXL makes the picture; the SDXL refiner finishes its details."
        case .hiresFix: return "A picture is made, enlarged and refined at the larger size."
        case .customVAE: return "Pictures are decoded with a standalone VAE instead of the model\u{2019}s own."
        }
    }

    var symbol: String {
        switch self {
        case .textToImage, .imageToImage: return "photo"
        case .sdxlRefiner: return "wand.and.stars"
        case .hiresFix: return "arrow.up.left.and.arrow.down.right"
        case .customVAE: return "paintpalette"
        case .textToVideo, .imageToVideo: return "film"
        case .textToAudio: return "waveform"
        }
    }

    func document() -> WorkflowDocument {
        if isFineGrained {
            var graph = ImageGraph(name: title)
            switch self {
            case .sdxlRefiner: graph.useRefiner = true
            case .hiresFix: graph.width = 768; graph.height = 768; graph.hiresFactor = 1.5
            default: graph.useCustomVAE = true
            }
            return graph.document()
        }
        var document = WorkflowDocument(name: title)
        let registry = NodeRegistry.builtIn
        func add(_ type: NodeTypeID, _ x: Double, _ y: Double, _ parameters: [String: ParameterValue] = [:]) -> NodeID {
            let id = document.addNode(type, at: CanvasPoint(x: x, y: y), registry: registry)
            for (key, value) in parameters { document.setParameter(key, of: id, to: value) }
            return id
        }
        func link(_ from: NodeID, _ out: String, _ to: NodeID, _ input: String) {
            _ = try? document.connect(from: PortRef(node: from, port: out), to: PortRef(node: to, port: input), registry: registry)
        }
        let (generator, output, saver, saverPort): (NodeTypeID, String, NodeTypeID, String) = {
            switch self {
            case .sdxlRefiner, .hiresFix, .customVAE: return (BuiltInNodes.textToImage, "image", BuiltInNodes.saveImage, "image")
            case .textToImage: return (BuiltInNodes.textToImage, "image", BuiltInNodes.saveImage, "image")
            case .imageToImage: return (BuiltInNodes.imageToImage, "image", BuiltInNodes.saveImage, "image")
            case .textToVideo: return (BuiltInNodes.textToVideo, "video", BuiltInNodes.saveVideo, "video")
            case .imageToVideo: return (BuiltInNodes.imageToVideo, "video", BuiltInNodes.saveVideo, "video")
            case .textToAudio: return (BuiltInNodes.textToAudio, "audio", BuiltInNodes.saveAudio, "audio")
            }
        }()
        let placeholder: String = {
            switch self {
            case .textToVideo, .imageToVideo: return "a red fox trotting through fresh snow at dawn, slow tracking shot"
            case .textToAudio: return "warm lo-fi beat with soft piano, 80 BPM"
            default: return "a lighthouse on a cliff at dusk, oil painting"
            }
        }()
        let prompt = add(BuiltInNodes.prompt, 0, 0, ["text": .string(placeholder)])
        let model = add(BuiltInNodes.loadModel, 0, 160)
        let generate = add(generator, 320, 40)
        let save = add(saver, 640, 80)
        link(model, "model", generate, "model")
        link(prompt, "text", generate, "prompt")
        link(generate, output, save, saverPort)
        if self == .imageToImage || self == .imageToVideo {
            let image = add(BuiltInNodes.loadImage, 0, 280)
            link(image, "image", generate, "image")
        }
        return document
    }
}
