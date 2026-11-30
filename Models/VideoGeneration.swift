import Foundation

nonisolated enum VideoCodec: String, Codable, CaseIterable, Identifiable, Sendable {
    case h264, hevc

    var id: String { rawValue }
    var title: String {
        switch self {
        case .h264: return "H.264 (plays everywhere)"
        case .hevc: return "HEVC (smaller files)"
        }
    }
}

/// What each video family accepts: frame counts are `multiple × k + 1`, sizes
/// are multiples of `sizeMultiple`, and each was trained at a frame rate.
nonisolated struct VideoRules: Equatable, Sendable {
    var variant: VideoVariant = .ltxVideo
    var frameMultiple: Int
    var sizeMultiple: Int
    var minFrames: Int
    var maxFrames: Int
    var fps: Double
    var width: Int
    var height: Int
    var frames: Int
    var steps: Int
    var guidance: Double
    var negativePrompt: String
    /// The family can animate a still image.
    var canStartFromImage: Bool
    /// Image-to-video only: a start image is required.
    var requiresStartImage = false
    /// Video LoRAs can be applied (Phase 6).
    var supportsLoRA = false
    /// Can restyle an existing clip (Phase 6).
    var supportsVideoToVideo = false
    var preview: VideoPreview = .none
    /// Wan 2.2 A14B: guidance for the low-noise expert (nil: one expert).
    var secondGuidance: Double?
    /// Decode in tiles to lower the peak. True for every family before Phase 6; false for Wan 2.2
    /// TI2V-5B, whose tiled decode needed far more memory on Apple GPUs (measured: 37 → 95 GB at 640×352).
    var vaeTiling = true

    init(variant: VideoVariant = .ltxVideo, frameMultiple: Int, sizeMultiple: Int, minFrames: Int, maxFrames: Int, fps: Double,
         width: Int, height: Int, frames: Int, steps: Int, guidance: Double, negativePrompt: String, canStartFromImage: Bool,
         requiresStartImage: Bool = false, supportsLoRA: Bool = false, supportsVideoToVideo: Bool = false,
         preview: VideoPreview = .none, secondGuidance: Double? = nil, vaeTiling: Bool = true) {
        self.variant = variant
        self.frameMultiple = frameMultiple
        self.sizeMultiple = sizeMultiple
        self.minFrames = minFrames
        self.maxFrames = maxFrames
        self.fps = fps
        self.width = width
        self.height = height
        self.frames = frames
        self.steps = steps
        self.guidance = guidance
        self.negativePrompt = negativePrompt
        self.canStartFromImage = canStartFromImage
        self.requiresStartImage = requiresStartImage
        self.supportsLoRA = supportsLoRA
        self.supportsVideoToVideo = supportsVideoToVideo
        self.preview = preview
        self.secondGuidance = secondGuidance
        self.vaeTiling = vaeTiling
    }

    /// The family's rules when only the architecture is known (from `VideoFamilies`).
    static func forArchitecture(_ architecture: ModelArchitecture) -> VideoRules {
        VideoFamilies.rules(VideoFamilies.variant(for: architecture))
    }

    /// The rules for this model's variant (Wan 2.2 TI2V-5B and A14B differ).
    static func forModel(_ model: RunnableModel) -> VideoRules {
        VideoFamilies.rules(VideoFamilies.variant(for: model))
    }

    /// Nearest valid frame count (`multiple × k + 1`) within the family's range.
    func validFrames(_ frames: Int) -> Int {
        let k = (Double(frames - 1) / Double(frameMultiple)).rounded()
        return min(max(Int(k) * frameMultiple + 1, minFrames), maxFrames)
    }

    func validSize(_ value: Int) -> Int {
        let bounded = min(max(value, 256), 1280)
        return max(sizeMultiple, Int((Double(bounded) / Double(sizeMultiple)).rounded()) * sizeMultiple)
    }

    /// Aspect-ratio presets at about the family's native pixel count.
    var sizePresets: [SizePreset] {
        let area = Double(width * height)
        let ratios: [(String, Double, Double)] = [("Landscape 3:2", 3, 2), ("Wide 16:9", 16, 9), ("Square", 1, 1),
                                                  ("Portrait 2:3", 2, 3), ("Tall 9:16", 9, 16)]
        return ratios.map { label, w, h in
            let preciseWidth = (area * w / h).squareRoot()
            return SizePreset(label: label, width: validSize(Int(preciseWidth)), height: validSize(Int(area / preciseWidth)))
        }
    }
}

nonisolated struct VideoGenerationRequest: Codable, Equatable, Sendable {
    var prompt: String
    var negativePrompt: String = ""
    var width: Int
    var height: Int
    var frames: Int
    var fps: Double
    var steps: Int
    var guidance: Double
    var seed: UInt32?
    /// Clips per run.
    var count: Int = 1
    var codec: VideoCodec = .h264
    /// Animate this picture (image-to-video).
    var startImage: URL?
    // Added in Phase 6. Optional, so requests saved earlier still decode.
    /// Wan 2.2 A14B: guidance for the low-noise expert.
    var guidance2: Double?
    /// Video LoRAs.
    var loras: [LoRASelection]?
    /// Video to video: restyle this clip.
    var sourceVideo: URL?
    /// Video to video: how much to change the clip (0 keeps it, 1 ignores it).
    var strength: Double?

    var durationSeconds: Double { Double(frames) / max(fps, 1) }

    static func defaults(for model: RunnableModel) -> VideoGenerationRequest {
        let rules = VideoRules.forModel(model)
        var request = VideoGenerationRequest(prompt: "", negativePrompt: rules.negativePrompt, width: rules.width, height: rules.height,
                                             frames: rules.frames, fps: rules.fps, steps: rules.steps, guidance: rules.guidance)
        request.guidance2 = rules.secondGuidance
        if model.isDistilled {
            request.steps = 8
            request.guidance = 1
        }
        return request
    }

    /// Snaps sizes and frame count to what the model's variant accepts.
    func normalized(for model: RunnableModel) -> VideoGenerationRequest {
        normalized(rules: VideoRules.forModel(model))
    }

    /// Snaps sizes and frame count to what the family accepts.
    func normalized(for architecture: ModelArchitecture) -> VideoGenerationRequest {
        normalized(rules: VideoRules.forArchitecture(architecture))
    }

    func normalized(rules: VideoRules) -> VideoGenerationRequest {
        var copy = self
        copy.width = rules.validSize(width)
        copy.height = rules.validSize(height)
        copy.frames = rules.validFrames(frames)
        copy.steps = min(max(steps, 1), 100)
        copy.count = min(max(count, 1), 4)
        return copy
    }

    func estimateSettings(for architecture: ModelArchitecture) -> EstimateSettings {
        var settings = EstimateSettings.defaults(for: architecture, mediaKind: .video)
        settings.width = width
        settings.height = height
        settings.frames = frames
        settings.batchSize = count
        return settings
    }
}

nonisolated struct VideoGenerationResult: Sendable {
    var files: [URL]
    var seed: UInt32
    /// Generation plus encoding.
    var seconds: Double
    var peakMemoryBytes: UInt64
    var width: Int
    var height: Int
    var frames: Int
    var fps: Double
}
