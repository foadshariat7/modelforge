import Foundation

/// Turns weights + settings into memory estimates. Pure functions, no I/O,
/// so they can run on every slider change.
///
/// **Inference**
///
///     Total = Weights (every component, at the load precision)
///           + Activations (resolution × frames × batch, or audio length)
///           + Framework overhead (~2 GB for Python + PyTorch/MPS, measured)
///
/// The *minimum* loads one component at a time (encode prompt → unload
/// encoders → denoise → decode), so it's the largest single component plus
/// activations. On Apple silicon, CPU "offloading" doesn't save memory
/// (CPU and GPU share it), which is why the minimum comes from sequential loading.
///
/// **Training (LoRA)**
///
///     Total = max(all parts loaded while preparing captions,
///                 Frozen denoiser + VAE
///                 + Trainable params × (fp32 weight 4 B + gradient 4 B + optimizer state)
///                 + Activations (resolution, batch, gradient checkpointing; measured per family)
///                 + Overhead (~1.5 GB))
///
/// Activation coefficients are deliberately rough and per family. They're the
/// least certain part; Milestone 5 logs real peak usage locally to calibrate them.
nonisolated enum MemoryEstimator {
    static let gib = ByteFormatting.gib
    /// Python + PyTorch/MPS allocator pools and kernels beyond the weights.
    /// Measured: sd-turbo (2.6 GB of fp16 weights) idles at 4.6 GB and peaks at
    /// 6.0 GB at 512×512 on an M5 Max, so ~2 GB of non-weight resident memory.
    static let inferenceOverheadBytes = UInt64(2.0 * gib)
    static let minimumOverheadBytes = UInt64(1.5 * gib)
    /// Training: Python + PyTorch beyond the GPU allocations (measured: footprint − MPS driver ≈ 1.4 GiB).
    static let trainingOverheadBytes = UInt64(1.5 * gib)

    // MARK: - Weights

    /// Bytes a component occupies once loaded at `precision`.
    /// Quantized storage (GGUF, MLX 4-bit, bitsandbytes) always loads as stored.
    static func loadedBytes(_ component: ComponentWeights, precision: PrecisionChoice) -> UInt64 {
        if component.isQuantized { return component.storedBytes }
        return UInt64((Double(component.parameterCount) * precision.bytesPerParameter).rounded())
    }

    // MARK: - Activations

    /// Activation profile per family, in GiB.
    struct ActivationProfile: Sendable {
        /// Image: peak working memory per megapixel per image (denoising or VAE decode, whichever is larger).
        var gibPerMegapixel: Double = 0
        /// Video: per frame-megapixel (frames × megapixels).
        var gibPerFrameMegapixel: Double = 0
        /// Video: attention grows with the square of the transformer's sequence length.
        /// GiB per (1000 tokens)², with tokens = latent frames × latent height × latent width.
        var gibPerKiloTokenSquared: Double = 0
        /// Pixels per token side, and frames per latent frame (VAE compression × patch size).
        var tokenPixels: Int = 16
        var tokenFrames: Int = 4
        /// Audio: per second of output.
        var gibPerSecond: Double = 0
        /// Fixed working memory regardless of size.
        var baseGiB: Double = 0.3
    }

    static func activationProfile(for architecture: ModelArchitecture, mediaKind: MediaKind?) -> ActivationProfile {
        switch architecture {
        // VAE decode dominates image peaks (an SDXL 1024² decode needs ~3 GB without tiling).
        case .sd15, .sd2: return ActivationProfile(gibPerMegapixel: 2.7)
        case .sdxl: return ActivationProfile(gibPerMegapixel: 3.0)
        case .sd3, .flux1, .flux2: return ActivationProfile(gibPerMegapixel: 3.2, baseGiB: 0.5)
        case .wan: return ActivationProfile(gibPerFrameMegapixel: 0.30, baseGiB: 1.0)
        // Measured with LTX-Video 0.9.5 (bf16) on MPS. Denoising peaks above the 14.8 GiB of weights:
        // 3,328 tokens +7.9 GiB, 4,992 +16.3, 5,200 +17.6, 7,488 +36.1 (≈ 0.65 GiB per 1000²
        // tokens). The tiled VAE decode and the run's other buffers add ~4.5 GiB: a whole
        // 768×512×97 run peaked at 38.0 GiB (estimate 37.5).
        case .ltxVideo: return ActivationProfile(gibPerKiloTokenSquared: 0.65, tokenPixels: 32, tokenFrames: 8, baseGiB: 4.5)
        // LTX-2: LTX's token layout with a larger transformer and an audio stream; provisional until measured.
        case .ltx2: return ActivationProfile(gibPerKiloTokenSquared: 1.0, tokenPixels: 32, tokenFrames: 8, baseGiB: 8)
        case .cogVideoX: return ActivationProfile(gibPerFrameMegapixel: 0.40, baseGiB: 1.0)
        // Measured with HunyuanVideo 1.5 (bf16) on MPS with ModelForge's MLX attention and
        // cache-flushing decoder: 848×480, 97 frames peaked at 57.0 GiB over ~31 GiB of weights.
        case .hunyuanVideo: return ActivationProfile(gibPerFrameMegapixel: 0.6, baseGiB: 1.5)
        // Measured with musicgen-small on MPS (with cache flushing): 4.6 GB peak at 5 s, 7.1 GB at 10 s.
        case .musicGen: return ActivationProfile(gibPerSecond: 0.25)
        case .stableAudio: return ActivationProfile(gibPerSecond: 0.05)
        case .aceStep: return ActivationProfile(gibPerSecond: 0.04)
        case .audioLDM2: return ActivationProfile(gibPerSecond: 0.06)
        case .unknown:
            switch mediaKind {
            case .video: return ActivationProfile(gibPerFrameMegapixel: 0.30, baseGiB: 1.0)
            case .audio: return ActivationProfile(gibPerSecond: 0.05)
            case .image, .none: return ActivationProfile(gibPerMegapixel: 3.0)
            }
        }
    }

    static func activationBytes(architecture: ModelArchitecture, mediaKind: MediaKind?, settings: EstimateSettings) -> UInt64 {
        let profile = activationProfile(for: architecture, mediaKind: mediaKind)
        let kind = architecture.mediaKind ?? mediaKind ?? .image
        let batch = Double(max(1, settings.batchSize))
        let variable: Double
        switch kind {
        case .image:
            if [.sd15, .sd2].contains(architecture) {
                variable = unetActivationsGiB(settings) * batch
            } else {
                variable = profile.gibPerMegapixel * settings.megapixels * batch
            }
        case .video:
            let linear = profile.gibPerFrameMegapixel * settings.megapixels * Double(max(1, settings.frames))
            let tokens = videoTokens(settings, profile: profile) / 1000
            variable = (linear + profile.gibPerKiloTokenSquared * tokens * tokens) * batch
        case .audio: variable = profile.gibPerSecond * max(0, settings.durationSeconds) * batch
        }
        return UInt64(((profile.baseGiB + variable) * gib).rounded())
    }

    /// SD 1.x/2.x UNet working memory per image, measured on MPS with DreamShaper 8 (fp16, guidance 7.5,
    /// per image pair): unsliced 5.9 / 16.1 / 54.5 GiB at 512² / 768² / 1024² (attention grows with the
    /// square of the latent token count); sliced with fp32 attention math 2.4 / 5.3 / 16.2 GiB.
    /// Guidance doubles the batch.
    static func unetActivationsGiB(_ settings: EstimateSettings) -> Double {
        let megapixels = settings.megapixels
        let perPass: Double
        if settings.attentionSlicing {
            let kiloTokens = megapixels * 1_048_576 / 64 / 1000
            perPass = max(4.85 * megapixels, 0.0302 * kiloTokens * kiloTokens)
        } else {
            let kiloTokens = megapixels * 1_048_576 / 64 / 1000 // latent pixels = tokens at the first attention level
            perPass = max(12 * megapixels, 0.105 * kiloTokens * kiloTokens)
        }
        return perPass * (settings.guidance ? 2 : 1)
    }

    /// Transformer sequence length for one video.
    static func videoTokens(_ settings: EstimateSettings, profile: ActivationProfile) -> Double {
        let latentFrames = (max(1, settings.frames) - 1) / max(1, profile.tokenFrames) + 1
        let side = max(1, profile.tokenPixels)
        return Double(latentFrames * (settings.height / side) * (settings.width / side))
    }

    // MARK: - Inference estimate

    static func estimate(
        variant: WeightsVariant,
        architecture: ModelArchitecture,
        mediaKind: MediaKind?,
        settings: EstimateSettings
    ) -> MemoryEstimate {
        let loaded = variant.components.map { ($0, loadedBytes($0, precision: settings.precision)) }
        let weights = loaded.reduce(0) { $0 + $1.1 }
        let largest = loaded.map(\.1).max() ?? 0
        let activations = activationBytes(architecture: architecture, mediaKind: mediaKind, settings: settings)

        var lines = loaded.map { component, bytes in
            EstimateLine(label: componentLabel(component), bytes: bytes)
        }
        lines.append(EstimateLine(label: activationLabel(architecture: architecture, mediaKind: mediaKind, settings: settings), bytes: activations))
        lines.append(EstimateLine(label: "Framework overhead", bytes: inferenceOverheadBytes))

        let quantizedLabel = variant.isQuantized ? variant.precisionLabel : nil
        return MemoryEstimate(
            weightsBytes: weights,
            largestComponentBytes: largest,
            activationsBytes: activations,
            overheadBytes: inferenceOverheadBytes,
            minimumBytes: largest + activations + minimumOverheadBytes,
            recommendedBytes: weights + activations + inferenceOverheadBytes,
            confidence: variant.confidence,
            precisionLabel: quantizedLabel ?? settings.precision.title,
            lines: lines
        )
    }

    /// The variant to show by default: the highest-quality one that runs
    /// comfortably, else the smallest. "Quality" here is simply size: for the
    /// same model, larger usually means higher precision.
    static func preferredVariantIndex(
        variants: [WeightsVariant],
        architecture: ModelArchitecture,
        mediaKind: MediaKind?,
        budget: MemoryBudget,
        modelName: String? = nil
    ) -> Int? {
        guard !variants.isEmpty else { return nil }
        let estimates = variants.map {
            estimate(variant: $0, architecture: architecture, mediaKind: mediaKind,
                     settings: .defaults(for: architecture, mediaKind: mediaKind, modelName: modelName))
        }
        let comfortable = estimates.indices.filter { budget.tier(for: estimates[$0]) == .comfortable }
        if let best = comfortable.max(by: { estimates[$0].recommendedBytes < estimates[$1].recommendedBytes }) {
            return best
        }
        return estimates.indices.min { estimates[$0].recommendedBytes < estimates[$1].recommendedBytes }
    }

    // MARK: - Training estimate

    /// LoRA parameters per rank per base parameter, used when tensor shapes are
    /// unavailable. Derived from attention-only LoRAs: SD 1.5's attention
    /// projections sum to ~205K (in+out) dims over 860M params ≈ 2.4e-4.
    static let loraDimsPerParameter = 2.4e-4

    /// Training working memory (activations kept for backprop) per family, in GiB:
    /// `base + perKiloTokenSquared × (tokens / 1000)² × batch`, where tokens are the
    /// latent positions at the denoiser's first attention level (`tokenPixels` image
    /// pixels per token side). With gradient checkpointing off, × `withoutCheckpointing`.
    struct TrainingProfile: Sendable {
        var base: Double
        var perKiloTokenSquared: Double
        var tokenPixels: Int
        var withoutCheckpointing: Double
        /// Calibrated against real runs (otherwise a community estimate).
        var measured: Bool
    }

    /// Measured with ModelForge's trainer (bf16, rank 16, AdamW) on an M5 Max.
    /// SD 1.5 (sliced attention, fp32 scores): 512 px 6.2 GB, 768 px 12.9 GB, batch 2 7.0 GB,
    /// no checkpointing 11.2 GB. SDXL: 1024 px 14.3–15.1 GB, batch 2 18.9 GB, no checkpointing 42.6 GB.
    static func trainingProfile(for architecture: ModelArchitecture) -> TrainingProfile {
        switch architecture {
        case .sd15, .sd2:
            return TrainingProfile(base: 1.0, perKiloTokenSquared: 0.1034, tokenPixels: 8, withoutCheckpointing: 2.8, measured: true)
        case .sdxl:
            return TrainingProfile(base: 1.74, perKiloTokenSquared: 0.38, tokenPixels: 16, withoutCheckpointing: 4.8, measured: true)
        default:
            // Transformers (FLUX, SD 3): 2×2 patches of 8× latents; published LoRA runs, not yet measured here.
            return TrainingProfile(base: 2.0, perKiloTokenSquared: 0.5, tokenPixels: 16, withoutCheckpointing: 4.0, measured: false)
        }
    }

    /// Working memory while making a sample picture mid-training (guidance on; SDXL and SD 1.x
    /// sliced), same form as `TrainingProfile`. Measured: SDXL 1024 px run peak 17.2 GB, 768 px 12.1 GB;
    /// SD 1.5 512 px 7.0 GB.
    static func samplingActivationBytes(architecture: ModelArchitecture, resolution: Int) -> UInt64 {
        let (base, perKT2): (Double, Double)
        switch architecture {
        case .sd15, .sd2: (base, perKT2) = (2.5, 0.06)
        case .sdxl: (base, perKT2) = (2.84, 0.4446)
        default: (base, perKT2) = (3.0, 0.6)
        }
        let side = Double(max(64, resolution)) / Double(trainingProfile(for: architecture).tokenPixels)
        let kiloTokens = side * side / 1000
        return UInt64(((base + perKT2 * kiloTokens * kiloTokens) * gib).rounded())
    }

    static func trainingActivationBytes(architecture: ModelArchitecture, settings: TrainingSettings) -> UInt64 {
        let profile = trainingProfile(for: architecture)
        let side = Double(max(64, settings.resolution)) / Double(profile.tokenPixels)
        let kiloTokens = side * side / 1000
        var gibs = profile.base + profile.perKiloTokenSquared * kiloTokens * kiloTokens * Double(max(1, settings.batchSize))
        if !settings.gradientCheckpointing { gibs *= profile.withoutCheckpointing }
        return UInt64((gibs * gib).rounded())
    }

    /// How ModelForge trains (see mf_training_backend.py): every part is loaded to encode the
    /// captions once, then the text encoders are freed. Training keeps the denoiser, a 32-bit
    /// VAE (to encode images and decode samples), the LoRA and its optimizer, and activations.
    /// The estimate is the larger of the two phases.
    static func estimateTraining(
        variant: WeightsVariant,
        architecture: ModelArchitecture,
        settings: TrainingSettings
    ) -> TrainingEstimate {
        let all = variant.components.reduce(0) { $0 + loadedBytes($1, precision: settings.basePrecision) }
        let denoisers = variant.components.filter { $0.role == .denoiser }
        let denoiserBytes = denoisers.reduce(0) { $0 + loadedBytes($1, precision: settings.basePrecision) }
        let vaeBytes = variant.components.filter { $0.role == .vae }
            .reduce(UInt64(0)) { $0 + ($1.isQuantized ? $1.storedBytes : $1.parameterCount * 4) }
        let frozen = denoiserBytes + vaeBytes

        let knownDims = denoisers.reduce(0) { $0 + $1.loraTargetDimensionSum }
        let dims: UInt64 = knownDims > 0
            ? knownDims
            : UInt64(Double(denoisers.reduce(0) { $0 + $1.parameterCount }) * loraDimsPerParameter)
        let rank = UInt64(max(1, settings.loraRank))
        let trainable = dims * rank

        // fp32 trainable weight + fp32 gradient + optimizer state.
        let bytesPerTrainable = 4 + 4 + settings.optimizer.stateBytesPerParameter
        let trainableState = UInt64((Double(trainable) * bytesPerTrainable).rounded())
        let activations = trainingActivationBytes(architecture: architecture, settings: settings)

        let training = frozen + trainableState + activations + trainingOverheadBytes
        let preparing = all + trainingOverheadBytes
        let sampling = settings.makesSamples
            ? frozen + trainableState + samplingActivationBytes(architecture: architecture, resolution: settings.resolution) + trainingOverheadBytes
            : 0
        let extraWhilePreparing = preparing > max(training, sampling) ? preparing - training : 0
        let extraWhileSampling = extraWhilePreparing == 0 && sampling > training ? sampling - training : 0
        let profile = trainingProfile(for: architecture)
        var confidence = min(variant.confidence, knownDims > 0 ? .exact : .community)
        if !profile.measured { confidence = min(confidence, .community) }

        var lines = [
            EstimateLine(label: "Model being trained (frozen, \(settings.basePrecision.title))", bytes: denoiserBytes),
            EstimateLine(label: "VAE (32-bit, for images and samples)", bytes: vaeBytes),
            EstimateLine(label: "LoRA rank \(settings.loraRank): weights, gradients, \(settings.optimizer.title) state", bytes: trainableState),
            EstimateLine(label: "Activations (\(settings.resolution) px, batch \(settings.batchSize)\(settings.gradientCheckpointing ? ", checkpointing" : ""))", bytes: activations),
            EstimateLine(label: "Framework overhead", bytes: trainingOverheadBytes),
        ]
        if extraWhilePreparing > 0 {
            lines.append(EstimateLine(label: "Text encoders while preparing captions (freed before training)", bytes: extraWhilePreparing))
        }
        if extraWhileSampling > 0 {
            lines.append(EstimateLine(label: "Extra while making sample pictures", bytes: extraWhileSampling))
        }
        return TrainingEstimate(
            frozenWeightsBytes: frozen,
            trainableParameters: trainable,
            trainableStateBytes: trainableState,
            activationsBytes: activations,
            overheadBytes: trainingOverheadBytes + extraWhilePreparing + extraWhileSampling,
            totalBytes: training + extraWhilePreparing + extraWhileSampling,
            confidence: confidence,
            lines: lines
        )
    }

    /// Rough seconds per training step: measured on an M5 Max (40 GPU cores) with gradient
    /// checkpointing (SD 1.5 512 px 0.65 s, 768 px 1.2 s; SDXL 1024 px 1.8 s), scaled by GPU cores.
    static func trainingSecondsPerStep(architecture: ModelArchitecture, settings: TrainingSettings, gpuCores: Int?) -> Double {
        let megapixels = Double(settings.resolution * settings.resolution) / 1_048_576 * Double(max(1, settings.batchSize))
        let measured: Double
        switch architecture {
        case .sd15, .sd2: measured = 0.15 + 2.0 * megapixels
        case .sdxl: measured = 0.2 + 1.6 * megapixels
        default: measured = 0.5 + 6.0 * megapixels // FLUX: ~4× SDXL's compute per step
        }
        let checkpointing = settings.gradientCheckpointing ? 1.0 : 0.7
        let cores = Double(gpuCores ?? 10)
        return measured * checkpointing * 40 / max(8, cores)
    }

    // MARK: - Labels

    static func componentLabel(_ component: ComponentWeights) -> String {
        let pretty = component.name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "unet", with: "UNet")
            .replacingOccurrences(of: "vae", with: "VAE")
        let capitalized = pretty.prefix(1).uppercased() + pretty.dropFirst()
        let params = formatParameters(component.parameterCount)
        return component.confidence == .community ? "\(capitalized) (\(params), typical)" : "\(capitalized) (\(params))"
    }

    static func activationLabel(architecture: ModelArchitecture, mediaKind: MediaKind?, settings: EstimateSettings) -> String {
        let batch = settings.batchSize > 1 ? ", batch \(settings.batchSize)" : ""
        switch architecture.mediaKind ?? mediaKind ?? .image {
        case .image: return "Working memory (\(settings.width)\u{00D7}\(settings.height)\(batch))"
        case .video: return "Working memory (\(settings.width)\u{00D7}\(settings.height), \(settings.frames) frames\(batch))"
        case .audio: return "Working memory (\(Int(settings.durationSeconds)) s\(batch))"
        }
    }

    /// "11.9B", "860M", "84M".
    static func formatParameters(_ count: UInt64) -> String {
        let value = Double(count)
        if value >= 1e9 { return String(format: value >= 1e10 ? "%.0fB" : "%.1fB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0fM", value / 1e6) }
        if value >= 1e3 { return String(format: "%.0fK", value / 1e3) }
        return "\(count)"
    }
}

// MARK: - Budget integration

nonisolated extension MemoryBudget {
    /// Badge for a full estimate. Green/yellow come from the recommended
    /// (all-loaded) figure; if that doesn't fit but loading components one at a
    /// time does, it's still yellow ("may be slow"), per spec §3.1.
    func tier(for estimate: MemoryEstimate) -> CompatibilityTier {
        switch tier(forRequiredBytes: estimate.recommendedBytes) {
        case .comfortable: return .comfortable
        case .tight: return .tight
        case .insufficient:
            return estimate.minimumBytes <= usableBytes ? .tight : .insufficient
        }
    }
}
