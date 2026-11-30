import SwiftUI

extension CompatibilityTier {
    var color: Color {
        switch self {
        case .comfortable: return .green
        case .tight: return .yellow
        case .insufficient: return .red
        }
    }

    /// Distinct shapes as well as colors, so the badge reads without color vision.
    var symbol: String {
        switch self {
        case .comfortable: return "checkmark.circle.fill"
        case .tight: return "exclamationmark.triangle.fill"
        case .insufficient: return "xmark.octagon.fill"
        }
    }
}

/// The 🟢/🟡/🔴 compatibility badge shown next to every model.
struct CompatibilityBadge: View {
    enum Style { case full, compact }

    let tier: CompatibilityTier
    var style: Style = .full

    var body: some View {
        Group {
            switch style {
            case .full:
                Label(tier.title, systemImage: tier.symbol)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(tier.color.opacity(0.16), in: Capsule())
            case .compact:
                Image(systemName: tier.symbol)
                    .help(tier.title)
            }
        }
        .foregroundStyle(tier.color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Compatibility: \(tier.title)")
        .accessibilityHint(tier.detail)
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 8) {
        ForEach(CompatibilityTier.allCases, id: \.self) { tier in
            HStack {
                CompatibilityBadge(tier: tier)
                CompatibilityBadge(tier: tier, style: .compact)
            }
        }
    }
    .padding()
}
