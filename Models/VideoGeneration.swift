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
    /// The family can animate a still image with its text-to-video weights.
    var canStartFromImage: Bool

    static func forArchitecture(_ architecture: ModelArchitecture) -> VideoRules {
        switch architecture {
        case .wan:
            return VideoRules(frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 81, fps: 16,
                              width: 832, height: 480, frames: 81, steps: 40, guidance: 5,
                              negativePrompt: "bright tones, overexposed, static, blurred details, subtitles, worst quality, low quality, JPEG artifacts, ugly, deformed, disfigured, still picture, messy background",
                              canStartFromImage: false)
        case .cogVideoX:
            return VideoRules(frameMultiple: 8, sizeMultiple: 16, minFrames: 9, maxFrames: 49, fps: 8,
                              width: 720, height: 480, frames: 49, steps: 50, guidance: 6,
                              negativePrompt: "", canStartFromImage: false)
        case .hunyuanVideo:
            return VideoRules(frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 129, fps: 24,
                              width: 848, height: 480, frames: 61, steps: 30, guidance: 6,
                              negativePrompt: "", canStartFromImage: false)
        case .ltx2:
            // LTX-2 (2.0–2.5): video with a synchronized soundtrack; 32× spatial, 8× temporal compression.
            return VideoRules(frameMultiple: 8, sizeMultiple: 32, minFrames: 9, maxFrames: 241, fps: 24,
                              width: 768, height: 512, frames: 121, steps: 30, guidance: 3,
                              negativePrompt: "worst quality, inconsistent motion, blurry, jittery, distorted",
                              canStartFromImage: true)
        default: // LTX-Video
            return VideoRules(frameMultiple: 8, sizeMultiple: 32, minFrames: 9, maxFrames: 257, fps: 24,
                              width: 768, height: 512, frames: 97, steps: 40, guidance: 3,
                              negativePrompt: "worst quality, inconsistent motion, blurry, jittery, distorted",
                              canStartFromImage: true)
        }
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

    var durationSeconds: Double { Double(frames) / max(fps, 1) }

    static func defaults(for model: RunnableModel) -> VideoGenerationRequest {
        let rules = VideoRules.forArchitecture(model.architecture)
        var request = VideoGenerationRequest(prompt: "", negativePrompt: rules.negativePrompt, width: rules.width, height: rules.height,
                                             frames: rules.frames, fps: rules.fps, steps: rules.steps, guidance: rules.guidance)
        if model.isDistilled {
            request.steps = 8
            request.guidance = 1
        }
        return request
    }

    /// Snaps sizes and frame count to what the family accepts.
    func normalized(for architecture: ModelArchitecture) -> VideoGenerationRequest {
        let rules = VideoRules.forArchitecture(architecture)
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
