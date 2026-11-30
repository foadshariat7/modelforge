import Foundation

// MARK: - Weights (what's in the files)

/// How sure we are about an estimate. Shown next to every number.
nonisolated enum EstimateConfidence: Int, Codable, Comparable, Sendable {
    /// Lowest confidence first so `min()` gives the weakest link.
    case community = 0
    case fileSize = 1
    case exact = 2

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .exact: return "Measured weights"
        case .fileSize: return "Estimated from file size"
        case .community: return "Community estimate"
        }
    }

    var detail: String {
        switch self {
        case .exact: return "Weight sizes are measured from file headers. Total runtime memory is still an estimate and varies with settings and backend."
        case .fileSize: return "Based on the download size. Actual use may differ if the files store weights at a different precision than ModelForge loads."
        case .community: return "Based on published figures for this model family."
        }
    }
}

nonisolated enum ComponentRole: String, Codable, Sendable {
    /// UNet / diffusion transformer / audio language model: the part that runs every step.
    case denoiser
    case textEncoder
    case vae
    case audioCodec
    case other

    var title: String {
        switch self {
        case .denoiser: return "Model"
        case .textEncoder: return "Text encoder"
        case .vae: return "VAE"
        case .audioCodec: return "Audio codec"
        case .other: return "Other"
        }
    }
}

/// Weights of one pipeline component (e.g. `transformer`, `text_encoder_2`, `vae`).
nonisolated struct ComponentWeights: Codable, Hashable, Sendable {
    var name: String
    var role: ComponentRole
    /// Number of parameters. For quantized weights this is the *logical* count
    /// when known, otherwise an approximation from the stored size.
    var parameterCount: UInt64
    /// Bytes the weights occupy as stored.
    var storedBytes: UInt64
    /// Stored bytes grouped by safetensors dtype ("BF16", "F32", "U32", …).
    var bytesByDType: [String: UInt64]
    /// True for 4/8-bit quantized storage (GGUF, MLX, bitsandbytes). These load
    /// at their stored size; precision overrides don't apply.
    var isQuantized: Bool
    /// Sum of (in + out) dimensions of attention projection matrices. A LoRA of
    /// rank r adds r × this many parameters. 0 when unknown.
    var loraTargetDimensionSum: UInt64
    var confidence: EstimateConfidence

    /// Dominant precision label, e.g. "bf16", "fp32", "4-bit".
    var precisionLabel: String {
        if isQuantized { return quantizedLabel ?? "quantized" }
        guard let dominant = bytesByDType.max(by: { $0.value < $1.value })?.key else { return "unknown" }
        return Self.label(forDType: dominant)
    }

    /// Set for GGUF (e.g. "Q4_K_M") or MLX ("4-bit").
    var quantizedLabel: String?

    init(
        name: String,
        role: ComponentRole,
        parameterCount: UInt64,
        storedBytes: UInt64,
        bytesByDType: [String: UInt64] = [:],
        isQuantized: Bool = false,
        quantizedLabel: String? = nil,
        loraTargetDimensionSum: UInt64 = 0,
        confidence: EstimateConfidence
    ) {
        self.name = name
        self.role = role
        self.parameterCount = parameterCount
        self.storedBytes = storedBytes
        self.bytesByDType = bytesByDType
        self.isQuantized = isQuantized
        self.quantizedLabel = quantizedLabel
        self.loraTargetDimensionSum = loraTargetDimensionSum
        self.confidence = confidence
    }

    static func label(forDType dtype: String) -> String {
        switch dtype.uppercased() {
        case "F32": return "fp32"
        case "F16": return "fp16"
        case "BF16": return "bf16"
        case "F64": return "fp64"
        case let fp8 where fp8.hasPrefix("F8"): return "fp8"
        case "I8", "U8": return "int8"
        default: return dtype.lowercased()
        }
    }
}

/// One downloadable way of getting a model: e.g. the diffusers folder, or a
/// single `Q4_K_M.gguf` file. Repos with many quantizations have many variants.
nonisolated struct WeightsVariant: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var label: String
    var files: [ModelFile]
    var components: [ComponentWeights]
    var notes: [String]
    /// A LoRA adapter (applied on top of a base model) rather than a model.
    var isLoRA: Bool = false

    init(id: String, label: String, files: [ModelFile], components: [ComponentWeights], notes: [String], isLoRA: Bool = false) {
        self.id = id
        self.label = label
        self.files = files
        self.components = components
        self.notes = notes
        self.isLoRA = isLoRA
    }

    private enum CodingKeys: String, CodingKey { case id, label, files, components, notes, isLoRA }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        files = try c.decode([ModelFile].self, forKey: .files)
        components = try c.decode([ComponentWeights].self, forKey: .components)
        notes = try c.decode([String].self, forKey: .notes)
        isLoRA = try c.decodeIfPresent(Bool.self, forKey: .isLoRA) ?? false // older records
    }

    var diskBytes: UInt64 { files.reduce(0) { $0 + $1.sizeBytes } }
    var confidence: EstimateConfidence { components.map(\.confidence).min() ?? .community }
    var storedWeightBytes: UInt64 { components.reduce(0) { $0 + $1.storedBytes } }
    var isQuantized: Bool { components.contains { $0.role == .denoiser && $0.isQuantized } }
    var format: ModelFormat { files.first?.format ?? .other }

    var precisionLabel: String {
        let main = components.filter { $0.role == .denoiser }.max { $0.storedBytes < $1.storedBytes }
            ?? components.max { $0.storedBytes < $1.storedBytes }
        return main?.precisionLabel ?? "unknown"
    }
}

/// Everything ModelForge learned about a model's weights without downloading it.
nonisolated struct WeightsReport: Sendable {
    var architecture: ModelArchitecture
    var variants: [WeightsVariant]
    /// Where the numbers came from, for the detail view.
    var sourceDescription: String

    var isLoRA: Bool { !variants.isEmpty && variants.allSatisfy(\.isLoRA) }
}

// MARK: - Settings that change the estimate

/// Precision the weights are loaded at. Quantized files always load as stored.
nonisolated enum PrecisionChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case half, full, int8, fourBit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .half: return "16-bit (fp16/bf16)"
        case .full: return "32-bit (fp32)"
        case .int8: return "8-bit"
        case .fourBit: return "4-bit"
        }
    }

    /// Bytes per parameter including typical quantization metadata
    /// (group-wise scales/biases add ~0.06 byte at 4-bit, group size 64).
    var bytesPerParameter: Double {
        switch self {
        case .full: return 4
        case .half: return 2
        case .int8: return 1.03
        case .fourBit: return 0.5625
        }
    }
}

/// The generation settings that affect memory. Mirrors the workspace controls.
nonisolated struct EstimateSettings: Equatable, Sendable {
    var width: Int = 1024
    var height: Int = 1024
    var batchSize: Int = 1
    /// Video only.
    var frames: Int = 49
    /// Audio only.
    var durationSeconds: Double = 10
    var precision: PrecisionChoice = .half
    /// Image: classifier-free guidance runs the denoiser on two inputs at once (doubles working memory).
    var guidance = true
    /// Image: attention computed in slices (much less memory at large sizes). See `usesAttentionSlicing`.
    var attentionSlicing = false

    var megapixels: Double { Double(width * height) / 1_048_576 }

    /// Whether ModelForge slices attention (with fp32 attention math) for this family. Measured with
    /// SD 1.5 on MPS: 2.4–3.4× less working memory, as fast at 512² and faster from 768² up.
    static func usesAttentionSlicing(_ architecture: ModelArchitecture, megapixels: Double) -> Bool {
        [.sd15, .sd2].contains(architecture)
    }

    /// Sensible starting values per family (native resolution, typical length).
    /// `modelName` refines image defaults for distilled models (no guidance; SD 2 and SDXL Turbo at 512²),
    /// which is how they're run, so badges match real use.
    static func defaults(for architecture: ModelArchitecture, mediaKind: MediaKind?, modelName: String? = nil) -> EstimateSettings {
        var settings = EstimateSettings()
        switch architecture {
        case .sd15: settings.width = 512; settings.height = 512
        case .sd2: settings.width = 768; settings.height = 768
        case .wan: settings.width = 832; settings.height = 480; settings.frames = 81
        case .ltxVideo: settings.width = 768; settings.height = 512; settings.frames = 97
        case .ltx2: settings.width = 768; settings.height = 512; settings.frames = 121
        case .cogVideoX: settings.width = 720; settings.height = 480; settings.frames = 49
        case .hunyuanVideo: settings.width = 848; settings.height = 480; settings.frames = 61
        case .musicGen: settings.durationSeconds = 10; settings.precision = .full // loads in fp32 (see mf_audio_backend)
        case .stableAudio: settings.durationSeconds = 30
        case .aceStep: settings.durationSeconds = 60
        case .audioLDM2: settings.durationSeconds = 10
        default:
            if mediaKind == .video { settings.width = 768; settings.height = 512; settings.frames = 49 }
        }
        if let modelName, ModelNaming.isDistilled(modelName), (architecture.mediaKind ?? mediaKind) == .image {
            settings.guidance = false
            if architecture == .sd2 || (architecture == .sdxl && modelName.lowercased().contains("turbo")) {
                settings.width = 512; settings.height = 512
            }
        }
        settings.attentionSlicing = usesAttentionSlicing(architecture, megapixels: settings.megapixels)
        return settings
    }
}

// MARK: - Results

nonisolated struct EstimateLine: Hashable, Sendable {
    var label: String
    var bytes: UInt64
}

nonisolated struct MemoryEstimate: Equatable, Sendable {
    /// All components resident at once.
    var weightsBytes: UInt64
    /// The biggest single component: the floor when loading one at a time.
    var largestComponentBytes: UInt64
    var activationsBytes: UInt64
    var overheadBytes: UInt64
    /// Loading components one at a time (text encoders → denoiser → VAE).
    /// On Apple silicon "CPU offloading" doesn't free memory (CPU and GPU share it),
    /// so the minimum comes from sequential loading, not offloading.
    var minimumBytes: UInt64
    /// Everything loaded together: fastest, and what the badge is based on.
    var recommendedBytes: UInt64
    var confidence: EstimateConfidence
    var precisionLabel: String
    var lines: [EstimateLine]
}

nonisolated enum TrainingOptimizer: String, Codable, CaseIterable, Identifiable, Sendable {
    case adamW, adamW8bit, sgd
    var id: String { rawValue }

    var title: String {
        switch self {
        case .adamW: return "AdamW"
        case .adamW8bit: return "AdamW 8-bit"
        case .sgd: return "SGD"
        }
    }

    /// 8-bit AdamW needs bitsandbytes, which doesn't run on Apple GPUs; it's
    /// shown in estimates (for cloud training) but not offered for local runs.
    var runsOnMac: Bool { self != .adamW8bit }

    /// Optimizer state bytes per trainable parameter.
    var stateBytesPerParameter: Double {
        switch self {
        case .adamW: return 8      // two fp32 moments
        case .adamW8bit: return 2  // two int8 moments
        case .sgd: return 4        // one fp32 momentum buffer
        }
    }
}

/// The settings that change the training memory estimate.
nonisolated struct TrainingSettings: Codable, Equatable, Sendable {
    var loraRank: Int = 16
    var batchSize: Int = 1
    var resolution: Int = 1024
    var gradientCheckpointing: Bool = true
    var basePrecision: PrecisionChoice = .half
    var optimizer: TrainingOptimizer = .adamW
    /// Sample pictures during training (their generation can be the run's peak).
    var makesSamples: Bool = true

    init(loraRank: Int = 16, batchSize: Int = 1, resolution: Int = 1024, gradientCheckpointing: Bool = true,
         basePrecision: PrecisionChoice = .half, optimizer: TrainingOptimizer = .adamW, makesSamples: Bool = true) {
        self.loraRank = loraRank
        self.batchSize = batchSize
        self.resolution = resolution
        self.gradientCheckpointing = gradientCheckpointing
        self.basePrecision = basePrecision
        self.optimizer = optimizer
        self.makesSamples = makesSamples
    }

    private enum CodingKeys: String, CodingKey { case loraRank, batchSize, resolution, gradientCheckpointing, basePrecision, optimizer, makesSamples }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        loraRank = try c.decode(Int.self, forKey: .loraRank)
        batchSize = try c.decode(Int.self, forKey: .batchSize)
        resolution = try c.decode(Int.self, forKey: .resolution)
        gradientCheckpointing = try c.decode(Bool.self, forKey: .gradientCheckpointing)
        basePrecision = try c.decode(PrecisionChoice.self, forKey: .basePrecision)
        optimizer = try c.decode(TrainingOptimizer.self, forKey: .optimizer)
        makesSamples = try c.decodeIfPresent(Bool.self, forKey: .makesSamples) ?? true
    }
}

nonisolated struct TrainingEstimate: Equatable, Sendable {
    var frozenWeightsBytes: UInt64
    var trainableParameters: UInt64
    /// Trainable weights + gradients + optimizer states.
    var trainableStateBytes: UInt64
    var activationsBytes: UInt64
    var overheadBytes: UInt64
    var totalBytes: UInt64
    var confidence: EstimateConfidence
    var lines: [EstimateLine]
}
