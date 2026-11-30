import Foundation

nonisolated enum AudioFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case wav, mp3, flac

    var id: String { rawValue }
    var title: String {
        switch self {
        case .wav: return "WAV (uncompressed)"
        case .mp3: return "MP3 (small)"
        case .flac: return "FLAC (lossless)"
        }
    }
}

nonisolated struct AudioGenerationRequest: Codable, Equatable, Sendable {
    var prompt: String
    var negativePrompt: String = ""
    var durationSeconds: Double
    /// Classifier-free guidance; how closely to follow the prompt.
    var guidance: Double
    /// Diffusion models only (Stable Audio, AudioLDM 2); MusicGen generates token by token.
    var steps: Int
    var seed: UInt32?
    /// Variations per run.
    var count: Int = 1
    var format: AudioFormat = .wav
    /// MusicGen: continue this clip (or follow its melody with musicgen-melody).
    /// Stable Audio: start from this audio.
    var referenceAudio: URL?

    /// Longest clip each family produces well.
    static func maxDuration(for architecture: ModelArchitecture) -> Double {
        switch architecture {
        case .stableAudio: return 47
        case .musicGen: return 30
        case .aceStep: return 240
        default: return 30
        }
    }

    static func defaults(for model: RunnableModel) -> AudioGenerationRequest {
        switch model.architecture {
        case .stableAudio:
            return AudioGenerationRequest(prompt: "", durationSeconds: 30, guidance: 7, steps: 100)
        case .audioLDM2:
            return AudioGenerationRequest(prompt: "", durationSeconds: 10, guidance: 3.5, steps: 100)
        default: // MusicGen
            return AudioGenerationRequest(prompt: "", durationSeconds: 10, guidance: 3, steps: 0)
        }
    }

    var usesSteps: Bool { steps > 0 }

    func estimateSettings(for architecture: ModelArchitecture) -> EstimateSettings {
        var settings = EstimateSettings.defaults(for: architecture, mediaKind: .audio)
        settings.durationSeconds = durationSeconds
        settings.batchSize = count
        return settings
    }
}

nonisolated struct AudioGenerationResult: Sendable {
    var files: [URL]
    var seed: UInt32
    var seconds: Double
    var peakMemoryBytes: UInt64
    var sampleRate: Int
    /// Per file: 0…1 amplitude peaks for drawing waveforms.
    var peaks: [[Float]]
}

/// What a queued job generates.
nonisolated enum GenerationPayload: Equatable, Sendable {
    case image(ImageGenerationRequest)
    case audio(AudioGenerationRequest)
    case video(VideoGenerationRequest)

    var prompt: String {
        switch self {
        case .image(let request): return request.prompt
        case .audio(let request): return request.prompt
        case .video(let request): return request.prompt
        }
    }

    var kind: GenerationRecord.Kind {
        switch self {
        case .image: return .image
        case .audio: return .audio
        case .video: return .video
        }
    }

    var summary: String {
        switch self {
        case .image(let request): return "\(request.width)\u{00D7}\(request.height)"
        case .audio(let request): return "\(Int(request.durationSeconds)) s \(request.format.rawValue.uppercased())"
        case .video(let request): return "\(request.width)\u{00D7}\(request.height), \(String(format: "%.1f", request.durationSeconds)) s"
        }
    }

    var totalSteps: Int {
        switch self {
        case .image(let request): return request.steps
        case .audio(let request): return max(request.steps, 1)
        case .video(let request): return request.steps
        }
    }

    var seed: UInt32? {
        switch self {
        case .image(let request): return request.seed
        case .audio(let request): return request.seed
        case .video(let request): return request.seed
        }
    }
}
