import SwiftUI

/// Stand-in for screens that later milestones implement.
/// TODO(Milestones 2–12): each `SidebarItem` gets its real view; see `SidebarItem.plannedMilestone`.
struct FeaturePlaceholderView: View {
    let item: SidebarItem

    var body: some View {
        ContentUnavailableView {
            Label(item.title, systemImage: item.systemImage)
        } description: {
            VStack(spacing: 6) {
                Text(item.summary)
                if let milestone = item.plannedMilestone {
                    Text("Coming in Milestone \(milestone).")
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .navigationTitle(item.title)
    }
}

#Preview {
    FeaturePlaceholderView(item: .discover)
}
