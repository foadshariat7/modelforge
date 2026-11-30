import SwiftUI

/// Version, automatic update checks and "Check Now" (Sparkle).
struct UpdatesSection: View {
    @Environment(AppState.self) private var appState
    @State private var automatic = false

    var body: some View {
        let updates = appState.updates
        Section {
            LabeledContent("Version", value: UpdateController.currentVersion)
            if updates.isEnabled {
                Toggle("Check for updates automatically", isOn: $automatic)
                    .onChange(of: automatic) { _, value in updates.automaticallyChecks = value }
                HStack {
                    if let last = updates.lastCheck {
                        Text("Last checked \(last.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check Now") { updates.checkForUpdates() }
                        .disabled(!updates.canCheckForUpdates)
                }
            } else {
                Text("This is a development build. Updates are available in release builds downloaded from the ModelForge website.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Updates")
        } footer: {
            if updates.isEnabled {
                Text("Updates are signed; ModelForge only installs ones signed with its own key.").foregroundStyle(.secondary)
            }
        }
        .onAppear { automatic = updates.automaticallyChecks }
    }
}
