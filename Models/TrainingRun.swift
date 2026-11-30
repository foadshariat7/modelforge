import Foundation
import SwiftData

// MARK: - Goal & presets

/// What the user wants the LoRA to learn. Sets sensible defaults.
nonisolated enum TrainingGoal: String, Codable, CaseIterable, Identifiable, Sendable {
    case style, subject, sound

    var id: String { rawValue }

    var title: String {
        switch self {
        case .style: return "Teach a style"
        case .subject: return "Teach a person, object or character"
        case .sound: return "Teach a sound or genre"
        }
    }

    var summary: String {
        switch self {
        case .style: return "A look you can apply to anything: a painting technique, a color palette, a kind of photography."
        case .subject: return "Something specific to put in new pictures: your pet, a product, a character you designed."
        case .sound: return "A genre, instrument or production style for music. Experimental."
        }
    }

    var systemImage: String {
        switch self {
        case .style: return "paintpalette"
        case .subject: return "person.crop.square"
        case .sound: return "waveform"
        }
    }

    var media: MediaKind { self == .sound ? .audio : .image }
    var isExperimental: Bool { self == .sound }

    /// Mirrored copies double a style dataset for free; they'd teach a subject's wrong side.
    var flipsImages: Bool { self == .style }

    var triggerPlaceholder: String {
        switch self {
        case .style: return "e.g. mfwatercolor"
        case .subject: return "e.g. mfbiscuit"
        case .sound: return "e.g. mflofi"
        }
    }

    var samplePromptExamples: [String] {
        switch self {
        case .style: return ["a lighthouse on a cliff at dusk", "portrait of an old fisherman"]
        case .subject: return ["sitting in a sunny garden", "on a wooden table, studio photo"]
        case .sound: return ["calm piano with soft drums", "upbeat guitar melody"]
        }
    }
}

nonisolated enum TrainingPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case quick, balanced, highQuality, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quick: return "Quick"
        case .balanced: return "Balanced"
        case .highQuality: return "High Quality"
        case .custom: return "Custom"
        }
    }

    var detail: String {
        switch self {
        case .quick: return "A first try in minutes. Good for checking your pictures and captions."
        case .balanced: return "Good results for most styles and subjects."
        case .highQuality: return "More detail and steps. Takes about twice as long."
        case .custom: return "Your own settings."
        }
    }

    var rank: Int {
        switch self {
        case .quick: return 8
        case .balanced, .custom: return 16
        case .highQuality: return 32
        }
    }

    /// Steps scale with the dataset (about 100 per image for a balanced run), within limits.
    func steps(imageCount: Int) -> Int {
        let count = max(1, imageCount)
        switch self {
        case .quick: return min(600, max(300, count * 40))
        case .balanced, .custom: return min(2000, max(800, count * 100))
        case .highQuality: return min(4000, max(1600, count * 200))
        }
    }
}

// MARK: - Configuration

/// Everything a training run needs besides its images. Saved with the run.
nonisolated struct TrainingConfig: Codable, Equatable, Sendable {
    var goal: TrainingGoal
    /// The LoRA's name in the Library (and its file name).
    var name: String
    /// A rare word the LoRA ties to what it learns; put it in prompts to use the LoRA.
    var trigger: String
    var preset: TrainingPreset
    /// Rank, batch, resolution, checkpointing, precision, optimizer (what changes memory).
    var memory: TrainingSettings
    var alpha: Int
    var learningRate: Double
    var steps: Int
    var saveEvery: Int
    var sampleEvery: Int
    var samplePrompts: [String]
    var flip: Bool
    var seed: Int
    /// Train on a rented GPU instead of this Mac (Cloud module), with the confirmed estimate.
    var cloudGPU: CloudGPU?
    var cloudEstimateUSD: Double?

    static func defaults(goal: TrainingGoal, architecture: ModelArchitecture, imageCount: Int) -> TrainingConfig {
        var config = TrainingConfig(
            goal: goal, name: "", trigger: "", preset: .balanced,
            memory: TrainingSettings(loraRank: 16, batchSize: 1, resolution: nativeResolution(architecture),
                                     gradientCheckpointing: true, basePrecision: .half, optimizer: .adamW),
            alpha: 16, learningRate: 1e-4, steps: 1000, saveEvery: 250, sampleEvery: 250,
            samplePrompts: Array(goal.samplePromptExamples.prefix(2)), flip: goal.flipsImages, seed: 42)
        config.apply(.balanced, imageCount: imageCount)
        return config
    }

    static func nativeResolution(_ architecture: ModelArchitecture) -> Int {
        switch architecture {
        case .sd15, .sd2: return 512
        default: return 1024
        }
    }

    mutating func apply(_ preset: TrainingPreset, imageCount: Int) {
        self.preset = preset
        guard preset != .custom else { return }
        memory.loraRank = preset.rank
        alpha = preset.rank
        steps = preset.steps(imageCount: imageCount)
        learningRate = 1e-4
        memory.batchSize = 1
        memory.gradientCheckpointing = true
        saveEvery = Self.roundedInterval(steps / 4)
        sampleEvery = Self.roundedInterval(steps / 4)
    }

    static func roundedInterval(_ value: Int) -> Int {
        max(50, (value / 50) * 50)
    }

    /// File-system-safe LoRA file stem.
    var fileStem: String {
        // No dots at all: a stem can't hide a ".." or become a hidden file.
        let cleaned = DownloadPlanner.sanitize(name.isEmpty ? "lora" : name)
            .replacingOccurrences(of: ".", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.isEmpty ? "lora" : String(cleaned.prefix(80))
    }
}

/// One training image (copied and resized into the run's folder) and its caption.
nonisolated struct TrainingItem: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    /// Where it came from (for display only; training uses `preparedPath`).
    var sourcePath: String
    /// Inside the run folder, e.g. "dataset/007.png".
    var preparedPath: String
    var caption: String
    var pixelWidth: Int
    var pixelHeight: Int
}

nonisolated struct TrainingSample: Codable, Hashable, Sendable {
    var step: Int
    /// Inside the run folder, e.g. "samples/step-000250-1.png".
    var path: String
}

// MARK: - Persistence

/// A training run: its settings, images, progress, results and where its files live.
@Model
final class TrainingRun {
    enum Status: String, Codable, CaseIterable {
        case draft, preparing, running, paused, completed, stopped, failed, cancelled

        var title: String {
            switch self {
            case .draft: return "Not started"
            case .preparing: return "Preparing"
            case .running: return "Training"
            case .paused: return "Paused"
            case .completed: return "Finished"
            case .stopped: return "Stopped early"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            }
        }

        var isActive: Bool { self == .preparing || self == .running }
        /// Can continue from its last checkpoint.
        var canResume: Bool { self == .paused || self == .failed || self == .stopped }
    }

    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var baseModelID: String
    var baseModelName: String
    var architectureRaw: String
    var configData: Data
    var itemsData: Data
    var statusRaw: String
    var step: Int
    var totalSteps: Int
    /// Loss per step (Float32, little-endian).
    var lossesData: Data
    var samplesData: Data
    var estimatedBytes: Int64
    var peakMemoryBytes: Int64
    var trainingSeconds: Double
    var errorMessage: String?
    /// The installed LoRA (`InstalledModel.id`) once finished.
    var loraModelID: String?
    var folderPath: String

    init(id: UUID = UUID(), config: TrainingConfig, baseModelID: String, baseModelName: String,
         architecture: ModelArchitecture, items: [TrainingItem], folder: URL, estimatedBytes: UInt64) {
        self.id = id
        self.name = config.name
        self.createdAt = .now
        self.updatedAt = .now
        self.baseModelID = baseModelID
        self.baseModelName = baseModelName
        self.architectureRaw = architecture.rawValue
        self.configData = (try? JSONEncoder().encode(config)) ?? Data()
        self.itemsData = (try? JSONEncoder().encode(items)) ?? Data()
        self.statusRaw = Status.draft.rawValue
        self.step = 0
        self.totalSteps = config.steps
        self.lossesData = Data()
        self.samplesData = Data()
        self.estimatedBytes = Int64(estimatedBytes)
        self.peakMemoryBytes = 0
        self.trainingSeconds = 0
        self.folderPath = folder.path
    }

    var status: Status {
        get { Status(rawValue: statusRaw) ?? .failed }
        set { statusRaw = newValue.rawValue; updatedAt = .now }
    }

    var architecture: ModelArchitecture { ModelArchitecture(rawValue: architectureRaw) ?? .unknown }
    var folder: URL { URL(fileURLWithPath: folderPath, isDirectory: true) }

    var config: TrainingConfig? {
        get { try? JSONDecoder().decode(TrainingConfig.self, from: configData) }
        set { if let newValue, let data = try? JSONEncoder().encode(newValue) { configData = data; name = newValue.name } }
    }

    var items: [TrainingItem] {
        get { (try? JSONDecoder().decode([TrainingItem].self, from: itemsData)) ?? [] }
        set { itemsData = (try? JSONEncoder().encode(newValue)) ?? itemsData }
    }

    var samples: [TrainingSample] {
        get { (try? JSONDecoder().decode([TrainingSample].self, from: samplesData)) ?? [] }
        set { samplesData = (try? JSONEncoder().encode(newValue)) ?? samplesData }
    }

    var losses: [Float] {
        get { Self.decodeLosses(lossesData) }
        set { lossesData = Self.encodeLosses(newValue) }
    }

    /// Whether a checkpoint exists to resume from.
    var hasCheckpoint: Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("checkpoint/state.json").path)
    }

    nonisolated static func encodeLosses(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for value in values {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    nonisolated static func decodeLosses(_ data: Data) -> [Float] {
        stride(from: 0, to: data.count - data.count % 4, by: 4).map { offset in
            var bits: UInt32 = 0
            for index in 0..<4 { bits |= UInt32(data[data.startIndex + offset + index]) << (8 * index) }
            return Float(bitPattern: bits)
        }
    }
}

/// Smoothed loss for the chart: an exponential moving average, as most trainers show.
nonisolated enum LossSmoothing {
    static func ema(_ values: [Float], factor: Float = 0.95) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(values.count)
        var average: Float?
        for value in values where value.isFinite {
            average = average.map { $0 * factor + value * (1 - factor) } ?? value
            result.append(average!)
        }
        return result
    }

    /// At most `limit` evenly spaced points (charts stay fast for long runs).
    static func downsample(_ values: [Float], limit: Int = 400) -> [(step: Int, value: Float)] {
        guard values.count > limit else { return values.enumerated().map { ($0.offset + 1, $0.element) } }
        let stride = Double(values.count) / Double(limit)
        return (0..<limit).map { index in
            let position = min(values.count - 1, Int(Double(index) * stride))
            return (position + 1, values[position])
        }
    }
}
