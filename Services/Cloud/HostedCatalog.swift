import Foundation

/// Everything a hosted model needs, independent of provider: the workspace's request in one shape.
nonisolated struct HostedRequest: Sendable {
    var media: MediaKind
    var prompt: String
    var negativePrompt = ""
    var width = 1024
    var height = 1024
    var steps: Int?
    var guidance: Double?
    var seed: UInt32?
    var count = 1
    var frames = 0
    var fps = 24.0
    var durationSeconds = 0.0
    /// A start picture (image-to-video), sent inline as a data URL.
    var startImageDataURL: String?

    var megapixels: Double { Double(width * height) / 1_000_000 }

    init(image request: ImageGenerationRequest) {
        media = .image
        prompt = request.prompt
        negativePrompt = request.negativePrompt
        width = request.width
        height = request.height
        steps = request.steps
        guidance = request.guidance
        seed = request.seed
        count = request.batchSize
    }

    init(video request: VideoGenerationRequest) {
        media = .video
        prompt = request.prompt
        negativePrompt = request.negativePrompt
        width = request.width
        height = request.height
        steps = request.steps
        guidance = request.guidance
        seed = request.seed
        count = request.count
        frames = request.frames
        fps = request.fps
        durationSeconds = request.durationSeconds
    }

    init(audio request: AudioGenerationRequest) {
        media = .audio
        prompt = request.prompt
        negativePrompt = request.negativePrompt
        steps = request.steps
        guidance = request.guidance
        seed = request.seed
        count = request.count
        durationSeconds = request.durationSeconds
    }
}

/// A model a hosted provider runs, matched to local model families, with its input mapping.
///
/// Input names follow each provider's model page (checked November 2026). Providers
/// change them occasionally; a rejected input shows the provider's own error message.
nonisolated struct HostedModel: Identifiable, Sendable {
    var provider: CloudProviderKind
    /// Provider model id, e.g. "fal-ai/flux/schnell" or "black-forest-labs/flux-schnell".
    var id: String
    var title: String
    var media: MediaKind
    var families: Set<ModelArchitecture>
    /// Lowercased words one of which must appear in the local model's name (empty: any model of the family).
    var nameMatch: [String] = []
    /// Image-to-video: the model needs a start picture.
    var needsStartImage = false
    /// Batch support: when false, `count` runs the model several times.
    var maxPerCall = 4
    /// Fallback price when the provider has no pricing API (Replicate) or it can't be reached.
    var tablePrice: HostedPrice?
    var input: @Sendable (HostedRequest) -> [String: JSONValue]

    func matches(_ model: RunnableModel) -> Bool {
        guard families.contains(model.architecture) else { return false }
        let name = model.name.lowercased()
        return nameMatch.isEmpty || nameMatch.contains { name.contains($0) }
    }
}

/// A provider price: `amount` USD per `unit`.
nonisolated struct HostedPrice: Equatable, Sendable {
    enum Unit: String, Sendable { case image, megapixel, video, second, request }
    var amount: Double
    var unit: Unit
    /// For the table: when the price was checked.
    var asOf: String?

    init(amount: Double, unit: Unit, asOf: String? = nil) {
        self.amount = amount
        self.unit = unit
        self.asOf = asOf
    }

    /// fal's unit strings ("image", "images", "megapixels", "MP", "video", "seconds", "per second" …).
    init?(amount: Double, falUnit: String) {
        let unit = falUnit.lowercased()
        self.amount = amount
        if unit.contains("megapixel") || unit == "mp" { self.unit = .megapixel }
        else if unit.contains("image") { self.unit = .image }
        else if unit.contains("video") { self.unit = .video }
        else if unit.contains("second") { self.unit = .second }
        else if unit.contains("request") || unit.contains("call") || unit.contains("run") { self.unit = .request }
        else { return nil }
    }

    /// Cost for a request, with the line shown in the breakdown.
    func cost(for request: HostedRequest) -> (usd: Double, line: String) {
        let count = Double(max(1, request.count))
        let each = SpendLimits.usd(amount)
        switch unit {
        case .image:
            return (amount * count, "\(Int(count)) \(count == 1 ? "picture" : "pictures") \u{00D7} \(each)")
        case .megapixel:
            // Billed per started megapixel, per picture.
            let perImage = max(1, request.megapixels.rounded(.up))
            return (amount * perImage * count, "\(Int(count)) \u{00D7} \(Int(perImage)) MP \u{00D7} \(each)/MP")
        case .video:
            return (amount * count, "\(Int(count)) \(count == 1 ? "clip" : "clips") \u{00D7} \(each)")
        case .second:
            let seconds = max(1, request.durationSeconds.rounded(.up))
            return (amount * seconds * count, "\(Int(count)) \u{00D7} \(Int(seconds)) s \u{00D7} \(each)/s")
        case .request:
            return (amount * count, "\(Int(count)) \u{00D7} \(each) per run")
        }
    }
}

nonisolated enum HostedCatalog {
    static func imageSize(_ r: HostedRequest) -> JSONValue {
        ["width": .number(Double(r.width)), "height": .number(Double(r.height))]
    }

    static func common(_ r: HostedRequest, steps: Bool = true, guidance: Bool = true, negative: Bool = true) -> [String: JSONValue] {
        var input: [String: JSONValue] = ["prompt": .string(r.prompt)]
        if negative, !r.negativePrompt.isEmpty { input["negative_prompt"] = .string(r.negativePrompt) }
        if steps, let value = r.steps { input["num_inference_steps"] = .number(Double(value)) }
        if guidance, let value = r.guidance { input["guidance_scale"] = .number(value) }
        if let seed = r.seed { input["seed"] = .number(Double(seed)) }
        return input
    }

    /// Replicate FLUX models take an aspect ratio rather than a size.
    static func aspectRatio(_ r: HostedRequest) -> String {
        let ratio = Double(r.width) / Double(max(1, r.height))
        let choices: [(String, Double)] = [("1:1", 1), ("16:9", 16 / 9), ("9:16", 9 / 16), ("4:3", 4 / 3), ("3:4", 3 / 4),
                                           ("3:2", 1.5), ("2:3", 2 / 3), ("21:9", 21 / 9), ("9:21", 9 / 21)]
        return choices.min { abs(log($0.1 / ratio)) < abs(log($1.1 / ratio)) }!.0
    }

    static let models: [HostedModel] = [
        // MARK: fal images
        HostedModel(provider: .fal, id: "fal-ai/flux/schnell", title: "FLUX.1 [schnell]", media: .image, families: [.flux1],
                    nameMatch: ["schnell"]) { r in
            var input = common(r, guidance: false, negative: false)
            input["image_size"] = imageSize(r)
            input["num_inference_steps"] = .number(Double(min(12, max(1, r.steps ?? 4))))
            input["num_images"] = .number(Double(min(4, r.count)))
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/flux/dev", title: "FLUX.1 [dev]", media: .image, families: [.flux1],
                    nameMatch: ["dev"]) { r in
            var input = common(r, negative: false)
            input["image_size"] = imageSize(r)
            input["num_images"] = .number(Double(min(4, r.count)))
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/fast-sdxl", title: "SDXL", media: .image, families: [.sdxl]) { r in
            var input = common(r)
            input["image_size"] = imageSize(r)
            input["num_images"] = .number(Double(min(8, r.count)))
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/stable-diffusion-v35-large", title: "Stable Diffusion 3.5 Large", media: .image,
                    families: [.sd3]) { r in
            var input = common(r)
            input["image_size"] = imageSize(r)
            input["num_images"] = .number(Double(min(4, r.count)))
            return input
        },
        // MARK: fal video
        HostedModel(provider: .fal, id: "fal-ai/ltx-video", title: "LTX-Video", media: .video, families: [.ltxVideo], maxPerCall: 1) { r in
            common(r)
        },
        HostedModel(provider: .fal, id: "fal-ai/ltx-video/image-to-video", title: "LTX-Video (from a picture)", media: .video,
                    families: [.ltxVideo], needsStartImage: true, maxPerCall: 1) { r in
            var input = common(r)
            if let image = r.startImageDataURL { input["image_url"] = .string(image) }
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/wan-t2v", title: "Wan 2.1", media: .video, families: [.wan], maxPerCall: 1) { r in
            var input = common(r, steps: false, guidance: false)
            input["resolution"] = .string(r.height >= 700 ? "720p" : "480p")
            input["num_frames"] = .number(Double(min(100, max(81, r.frames))))
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/hunyuan-video", title: "HunyuanVideo", media: .video, families: [.hunyuanVideo],
                    maxPerCall: 1) { r in
            var input = common(r, steps: false, guidance: false, negative: false)
            input["resolution"] = .string(r.height >= 700 ? "720p" : "480p")
            return input
        },
        HostedModel(provider: .fal, id: "fal-ai/cogvideox-5b", title: "CogVideoX 5B", media: .video, families: [.cogVideoX],
                    maxPerCall: 1) { r in
            common(r)
        },
        // MARK: fal audio
        HostedModel(provider: .fal, id: "fal-ai/stable-audio", title: "Stable Audio Open", media: .audio, families: [.stableAudio],
                    maxPerCall: 1) { r in
            var input: [String: JSONValue] = ["prompt": .string(r.prompt), "seconds_total": .number(min(47, max(1, r.durationSeconds.rounded())))]
            if let steps = r.steps { input["steps"] = .number(Double(steps)) }
            return input
        },
        // MARK: Replicate (official models: per-picture prices, no pricing API)
        HostedModel(provider: .replicate, id: "black-forest-labs/flux-schnell", title: "FLUX.1 [schnell]", media: .image,
                    families: [.flux1], nameMatch: ["schnell"],
                    tablePrice: HostedPrice(amount: 0.003, unit: .image, asOf: "2025")) { r in
            var input: [String: JSONValue] = [
                "prompt": .string(r.prompt), "num_outputs": .number(Double(min(4, r.count))),
                "aspect_ratio": .string(aspectRatio(r)), "output_format": "png",
                "num_inference_steps": .number(Double(min(4, max(1, r.steps ?? 4)))),
            ]
            if let seed = r.seed { input["seed"] = .number(Double(seed)) }
            return input
        },
        HostedModel(provider: .replicate, id: "black-forest-labs/flux-dev", title: "FLUX.1 [dev]", media: .image,
                    families: [.flux1], nameMatch: ["dev"],
                    tablePrice: HostedPrice(amount: 0.025, unit: .image, asOf: "2025")) { r in
            var input: [String: JSONValue] = [
                "prompt": .string(r.prompt), "num_outputs": .number(Double(min(4, r.count))),
                "aspect_ratio": .string(aspectRatio(r)), "output_format": "png",
                "num_inference_steps": .number(Double(min(50, max(1, r.steps ?? 28)))),
            ]
            if let guidance = r.guidance { input["guidance"] = .number(guidance) }
            if let seed = r.seed { input["seed"] = .number(Double(seed)) }
            return input
        },
    ]

    /// Hosted models that can stand in for `model` (same family, matching variant).
    static func options(for model: RunnableModel, media: MediaKind, hasStartImage: Bool = false) -> [HostedModel] {
        models.filter { $0.media == media && $0.matches(model) && $0.needsStartImage == hasStartImage }
    }

    /// Every URL in a provider's output JSON (strings, or objects with a "url"), in order.
    static func outputURLs(_ value: JSONValue) -> [URL] {
        switch value {
        case .string(let text):
            if text.hasPrefix("https://"), let url = URL(string: text) { return [url] }
            return []
        case .array(let items):
            return items.flatMap(outputURLs)
        case .object(let fields):
            if case .string(let text)? = fields["url"], text.hasPrefix("https://"), let url = URL(string: text) { return [url] }
            // Common keys first, so pictures come before thumbnails or extra fields.
            let order = ["images", "image", "video", "videos", "audio_file", "audio", "output", "outputs"]
            let known = order.compactMap { fields[$0] }.flatMap(outputURLs)
            return known.isEmpty ? fields.keys.sorted().flatMap { outputURLs(fields[$0]!) } : known
        default:
            return []
        }
    }
}
