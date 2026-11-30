import SwiftUI

/// The sidebar's utility row: this Mac at a glance (opens My Mac) and Settings.
/// Detailed hardware facts live on the My Mac screen, not here.
struct SidebarHardwareFooter: View {
    @Environment(AppState.self) private var appState
    let isSelected: Bool
    let showMyMac: () -> Void
    let showSettings: () -> Void

    var body: some View {
        HStack(spacing: StudioTokens.Space.xxs) {
            Button(action: showMyMac) {
                HStack(spacing: StudioTokens.Space.xs) {
                    Image(systemName: "laptopcomputer")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("My Mac").font(.callout.weight(isSelected ? .semibold : .regular))
                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, StudioTokens.Space.xs)
                .contentShape(Rectangle())
                .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("My Mac, \(status)")
            .accessibilityHint("Shows memory and storage details")
            .help("Memory, storage and hardware details")

            Button(action: showSettings) {
                Image(systemName: "gearshape").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .help("Settings (\u{2318},)")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, StudioTokens.Space.xs)
        .padding(.bottom, StudioTokens.Space.xs)
    }

    /// e.g. "M5 Max · 107.5 GB for models"
    private var status: String {
        let chip = appState.hardware.chipName.replacingOccurrences(of: "Apple ", with: "")
        return "\(chip) \u{00B7} \(ByteFormatting.string(appState.memoryBudget.usableBytes)) for models"
    }
}
