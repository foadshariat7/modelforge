import Foundation

/// A video model variant (Phase 6). Variants of one family can differ in sizes, frame rate,
/// frame limits and modes (spec §10.2: Wan 2.2 TI2V-5B isn't Wan 2.2 A14B).
nonisolated enum VideoVariant: String, Codable, CaseIterable, Sendable {
    case wan, wan22T2V, wan22I2V, wan22TI2V
    case ltxVideo, ltx2, cogVideoX, hunyuanVideo

    var title: String {
        switch self {
        case .wan: return "Wan"
        case .wan22T2V: return "Wan 2.2 T2V A14B"
        case .wan22I2V: return "Wan 2.2 I2V A14B"
        case .wan22TI2V: return "Wan 2.2 TI2V-5B"
        case .ltxVideo: return "LTX-Video"
        case .ltx2: return "LTX-2"
        case .cogVideoX: return "CogVideoX"
        case .hunyuanVideo: return "HunyuanVideo"
        }
    }
}

/// How a family shows the clip while it's made.
nonisolated enum VideoPreview: String, Codable, Sendable {
    /// Steps only.
    case none
    /// The first latent frame decoded with the model's VAE at reduced size, every few steps.
    case firstFrame = "first_frame"
}

/// The one place for video family behavior: sizes, frames, defaults and what each variant can do.
/// `VideoRules.forArchitecture` and `VideoRules.forModel` read it.
nonisolated enum VideoFamilies {
    private static let wanNegative = "bright tones, overexposed, static, blurred details, subtitles, worst quality, low quality, JPEG artifacts, ugly, deformed, disfigured, still picture, messy background"
    private static let ltxNegative = "worst quality, inconsistent motion, blurry, jittery, distorted"

    static func rules(_ variant: VideoVariant) -> VideoRules {
        switch variant {
        case .wan:
            return VideoRules(variant: .wan, frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 81, fps: 16,
                              width: 832, height: 480, frames: 81, steps: 40, guidance: 5, negativePrompt: wanNegative,
                              canStartFromImage: false, supportsLoRA: true, supportsVideoToVideo: true, preview: .firstFrame)
        case .wan22T2V:
            // Two experts (high-noise, then low-noise); diffusers' reference settings: 4.0 then 3.0.
            return VideoRules(variant: variant, frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 81, fps: 16,
                              width: 832, height: 480, frames: 81, steps: 40, guidance: 4, negativePrompt: wanNegative,
                              canStartFromImage: false, supportsLoRA: true, supportsVideoToVideo: false, preview: .firstFrame,
                              secondGuidance: 3)
        case .wan22I2V:
            return VideoRules(variant: variant, frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 81, fps: 16,
                              width: 832, height: 480, frames: 81, steps: 40, guidance: 3.5, negativePrompt: wanNegative,
                              canStartFromImage: true, requiresStartImage: true, supportsLoRA: true, supportsVideoToVideo: false,
                              preview: .firstFrame, secondGuidance: 3.5)
        case .wan22TI2V:
            // 16× spatial VAE compression and 2×2 patches: sizes in steps of 32; trained at 720p, 24 fps, 121 frames.
            // Its own 48-channel VAE: tiled decoding needed far more memory on Apple GPUs (37 → 95 GB at
            // 640×352), and untiled it peaked at 65 GB at 1280×704×121, so tiling is off.
            // 30 steps rather than the reference 50: measured about 60 s per step at 1280×704×121 on an M5 Max,
            // and 10 steps already looked clean.
            return VideoRules(variant: variant, frameMultiple: 4, sizeMultiple: 32, minFrames: 5, maxFrames: 121, fps: 24,
                              width: 1280, height: 704, frames: 121, steps: 30, guidance: 5, negativePrompt: wanNegative,
                              // diffusers' Wan video-to-video pipeline handles neither TI2V's timesteps nor A14B's experts.
                              canStartFromImage: true, supportsLoRA: true, supportsVideoToVideo: false, preview: .firstFrame,
                              vaeTiling: false)
        case .cogVideoX:
            return VideoRules(variant: variant, frameMultiple: 8, sizeMultiple: 16, minFrames: 9, maxFrames: 49, fps: 8,
                              width: 720, height: 480, frames: 49, steps: 50, guidance: 6, negativePrompt: "",
                              canStartFromImage: false, supportsLoRA: false, supportsVideoToVideo: false, preview: .none)
        case .hunyuanVideo:
            return VideoRules(variant: variant, frameMultiple: 4, sizeMultiple: 16, minFrames: 5, maxFrames: 129, fps: 24,
                              width: 848, height: 480, frames: 61, steps: 30, guidance: 6, negativePrompt: "",
                              canStartFromImage: false, supportsLoRA: true, supportsVideoToVideo: false, preview: .none)
        case .ltx2:
            // LTX-2 (2.0–2.5): video with a synchronized soundtrack; 32× spatial, 8× temporal compression.
            return VideoRules(variant: variant, frameMultiple: 8, sizeMultiple: 32, minFrames: 9, maxFrames: 241, fps: 24,
                              width: 768, height: 512, frames: 121, steps: 30, guidance: 3, negativePrompt: ltxNegative,
                              canStartFromImage: true, supportsLoRA: false, supportsVideoToVideo: false, preview: .none)
        case .ltxVideo:
            return VideoRules(variant: variant, frameMultiple: 8, sizeMultiple: 32, minFrames: 9, maxFrames: 257, fps: 24,
                              width: 768, height: 512, frames: 97, steps: 40, guidance: 3, negativePrompt: ltxNegative,
                              canStartFromImage: true, supportsLoRA: true, supportsVideoToVideo: true, preview: .firstFrame)
        }
    }

    /// The variant for an architecture alone (no files to look at).
    static func variant(for architecture: ModelArchitecture) -> VideoVariant {
        switch architecture {
        case .wan: return .wan
        case .cogVideoX: return .cogVideoX
        case .hunyuanVideo: return .hunyuanVideo
        case .ltx2: return .ltx2
        default: return .ltxVideo
        }
    }

    /// The variant for an installed model, from what its files say (Phase 4 profile).
    static func variant(for model: RunnableModel) -> VideoVariant {
        let base = variant(for: model.architecture)
        guard base == .wan else { return base }
        let profile = model.profile
        guard profile.familyVersion == "2.2" else { return .wan }
        if profile.tasks.contains(.textToVideo) && profile.tasks.contains(.imageToVideo) { return .wan22TI2V }
        if profile.tasks == [.imageToVideo] { return .wan22I2V }
        if profile.experts != nil || profile.sizeLabel == "A14B" { return .wan22T2V }
        return .wan
    }
}
