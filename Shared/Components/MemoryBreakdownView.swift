import SwiftUI

/// Full memory breakdown for one estimate: totals, a bar against this Mac's
/// budget, per-component lines, confidence, and advice when it won't fit.
struct MemoryBreakdownView: View {
    let estimate: MemoryEstimate
    let budget: MemoryBudget
    /// Shown when the model doesn't fit (e.g. "Try the 4-bit version (~9 GB)").
    var suggestion: String?

    var body: some View {
        let tier = budget.tier(for: estimate)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recommended").font(.caption).foregroundStyle(.secondary)
                    Text(ByteFormatting.estimate(estimate.recommendedBytes))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Minimum").font(.caption).foregroundStyle(.secondary)
                    Text(ByteFormatting.estimate(estimate.minimumBytes))
                        .font(.title3).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                UsageBar(fraction: budget.utilization(forRequiredBytes: estimate.recommendedBytes),
                         tint: tier.color, markers: [MemoryBudget.comfortableFraction])
                HStack {
                    CompatibilityBadge(tier: tier)
                    Spacer()
                    Text("\(ByteFormatting.string(budget.usableBytes)) model memory budget")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if tier != .comfortable {
                Text(advice(for: tier))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(estimate.lines, id: \.self) { line in
                    GridRow {
                        Text(line.label).foregroundStyle(.secondary)
                        Text(ByteFormatting.string(line.bytes))
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                    }
                    .font(.callout)
                }
            }

            Divider()

            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(estimate.confidence.title).font(.callout.weight(.medium))
                    Text(estimate.confidence.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: confidenceSymbol)
            }
            Text("The lower estimate assumes sequential loading where supported; it is not a guarantee that this backend can run the model. Weights load as \(estimate.precisionLabel).")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
    }

    private var confidenceSymbol: String {
        switch estimate.confidence {
        case .exact: return "checkmark.seal"
        case .fileSize: return "doc.text.magnifyingglass"
        case .community: return "person.2"
        }
    }

    private func advice(for tier: CompatibilityTier) -> String {
        let need = ByteFormatting.estimate(estimate.recommendedBytes)
        let have = ByteFormatting.string(budget.usableBytes)
        switch tier {
        case .comfortable:
            return ""
        case .tight:
            if estimate.recommendedBytes > budget.usableBytes {
                return "Needs \(need) to load everything at once, but this Mac has \(have) for AI. It can still run by loading one part at a time, which is slower." + (suggestion.map { " \($0)" } ?? "")
            }
            return "Fits, but with little room to spare. Close other apps, or lower the resolution or batch size if it\u{2019}s slow."
        case .insufficient:
            return "This model needs \(need), but this Mac has \(have) for AI." + (suggestion.map { " \($0)" } ?? " Try a smaller or quantized version.")
        }
    }
}

/// Compact row element: "~12.4 GB" + badge + confidence; click for the breakdown.
struct MemoryRequirementView: View {
    let estimate: MemoryEstimate
    let budget: MemoryBudget
    var suggestion: String?
    @State private var showingBreakdown = false

    var body: some View {
        let tier = budget.tier(for: estimate)
        Button {
            showingBreakdown.toggle()
        } label: {
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ByteFormatting.estimate(estimate.recommendedBytes))
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                    CompatibilityBadge(tier: tier)
                }
                Text(estimate.confidence.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .help("Memory needed: \(ByteFormatting.estimate(estimate.recommendedBytes)) recommended, \(ByteFormatting.estimate(estimate.minimumBytes)) minimum. Click for details.")
        .popover(isPresented: $showingBreakdown, arrowEdge: .leading) {
            MemoryBreakdownView(estimate: estimate, budget: budget, suggestion: suggestion)
                .padding()
                .frame(width: 360)
        }
        .accessibilityLabel("Needs about \(ByteFormatting.string(estimate.recommendedBytes)) of memory. \(tier.title). \(estimate.confidence.title).")
        .accessibilityHint("Shows the memory breakdown")
    }
}
