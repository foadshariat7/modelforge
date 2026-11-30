import Foundation

/// The three-level compatibility badge shown next to every model.
nonisolated enum CompatibilityTier: String, CaseIterable, Sendable {
    /// Estimate is at most 70% of usable GPU memory.
    case comfortable
    /// Between 70% and 100%: may be slow or need offloading / lower settings.
    case tight
    /// More than 100%: won't fit.
    case insufficient

    var title: String {
        switch self {
        case .comfortable: return "Memory likely fits"
        case .tight: return "Memory is tight"
        case .insufficient: return "Not enough memory"
        }
    }

    var detail: String {
        switch self {
        case .comfortable:
            return "Fits well within this Mac\u{2019}s GPU memory."
        case .tight:
            return "May be slow or need offloading or lower settings."
        case .insufficient:
            return "Needs more memory than this Mac can give the GPU."
        }
    }
}

/// How much memory a model may use on this Mac, and the tier logic that turns
/// a memory estimate into a badge.
///
/// `MemoryEstimator` (Milestone 2) produces byte estimates; this type is the
/// single place that compares them with the hardware, so every screen shows
/// consistent badges.
nonisolated struct MemoryBudget: Equatable, Sendable {
    /// Upper bound of the green tier as a fraction of usable memory.
    static let comfortableFraction = 0.70
    /// The safety-margin setting is clamped to this range (percent).
    static let safetyMarginRange: ClosedRange<Double> = 0...50

    /// Memory the app treats as available for model execution.
    let usableBytes: UInt64

    init(usableBytes: UInt64) {
        self.usableBytes = usableBytes
    }

    /// - Parameters:
    ///   - hardware: the detected Mac.
    ///   - safetyMarginPercent: user setting; reserves this share of the GPU
    ///     working set for other apps (0–50%).
    init(hardware: HardwareProfile, safetyMarginPercent: Double) {
        let margin = min(max(safetyMarginPercent, Self.safetyMarginRange.lowerBound),
                         Self.safetyMarginRange.upperBound) / 100
        self.usableBytes = UInt64((Double(hardware.effectiveGPUWorkingSetBytes) * (1 - margin)).rounded())
    }

    /// Largest estimate that still gets the green badge.
    var comfortableLimitBytes: UInt64 {
        UInt64((Double(usableBytes) * Self.comfortableFraction).rounded(.down))
    }

    /// Required / usable. `> 1` means it doesn't fit.
    func utilization(forRequiredBytes required: UInt64) -> Double {
        guard usableBytes > 0 else { return .infinity }
        return Double(required) / Double(usableBytes)
    }

    func tier(forRequiredBytes required: UInt64) -> CompatibilityTier {
        if required <= comfortableLimitBytes { return .comfortable }
        if required <= usableBytes { return .tight }
        return .insufficient
    }
}
