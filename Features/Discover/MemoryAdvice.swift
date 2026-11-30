import Foundation

/// Friendly next steps when a model doesn't fit (spec §12: "Try the 4-bit version (~9 GB)…").
nonisolated enum MemoryAdvice {
    static func suggestion(
        report: WeightsReport,
        currentVariant: Int,
        mediaKind: MediaKind?,
        settings: EstimateSettings,
        budget: MemoryBudget
    ) -> String? {
        guard report.variants.indices.contains(currentVariant) else { return nil }
        let current = report.variants[currentVariant]
        let currentEstimate = MemoryEstimator.estimate(variant: current, architecture: report.architecture,
                                                       mediaKind: mediaKind, settings: settings)
        guard budget.tier(for: currentEstimate) != .comfortable else { return nil }

        // 1. A smaller variant in the same repo that fits.
        let alternatives = report.variants.enumerated()
            .filter { $0.offset != currentVariant }
            .map { ($0.element, MemoryEstimator.estimate(variant: $0.element, architecture: report.architecture,
                                                          mediaKind: mediaKind, settings: settings)) }
            .filter { budget.tier(for: $0.1) != .insufficient && $0.1.recommendedBytes < currentEstimate.recommendedBytes }
            .sorted { $0.1.recommendedBytes > $1.1.recommendedBytes }
        if let (variant, estimate) = alternatives.first {
            return "Try the \(variant.label) version (\(ByteFormatting.estimate(estimate.recommendedBytes)))."
        }

        // 2. Loading at lower precision.
        if !current.isQuantized, settings.precision != .fourBit {
            var lower = settings
            lower.precision = .fourBit
            let estimate = MemoryEstimator.estimate(variant: current, architecture: report.architecture,
                                                    mediaKind: mediaKind, settings: lower)
            if budget.tier(for: estimate) != .insufficient {
                return "Loading it at 4-bit would need about \(ByteFormatting.estimate(estimate.recommendedBytes)); look for a 4-bit (MLX or GGUF) version."
            }
        }

        // 3. Smaller output.
        if (mediaKind ?? report.architecture.mediaKind) != .audio {
            return "Lowering the resolution\((mediaKind ?? report.architecture.mediaKind) == .video ? " or frame count" : "") reduces working memory."
        }
        return nil
    }
}
