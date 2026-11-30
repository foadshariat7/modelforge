import SwiftUI

/// Settings → Cloud (shown when Cloud GPUs are on): keys, limits and instance behaviour.
struct CloudSettingsSection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var settings = appState.settings
        Section {
            Text("Cloud jobs use your own provider accounts and are billed by them. Before each job ModelForge shows the provider, GPU, time, cost and exactly what will be uploaded, and waits for you to confirm. Keys are kept in the Keychain.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(CloudProviderKind.allCases) { CloudKeyRow(provider: $0) }
        } header: {
            Text("Cloud Providers")
        }

        Section {
            LabeledContent("Per job") {
                TextField("Per job", value: $settings.cloudJobLimitUSD, format: .currency(code: "USD"))
                    .frame(width: 90).multilineTextAlignment(.trailing).labelsHidden()
                    .accessibilityLabel("Per-job spending limit in dollars")
            }
            LabeledContent("Per month") {
                TextField("Per month", value: $settings.cloudMonthlyLimitUSD, format: .currency(code: "USD"))
                    .frame(width: 90).multilineTextAlignment(.trailing).labelsHidden()
                    .accessibilityLabel("Monthly spending limit in dollars")
            }
            LabeledContent("Used this month") {
                Text("\(SpendLimits.usd(appState.cloud.spentThisMonth)) of \(SpendLimits.usd(settings.cloudMonthlyLimitUSD))").monospacedDigit()
            }
        } header: {
            Text("Spending Limits")
        } footer: {
            Text("Jobs estimated above a limit aren\u{2019}t started. A rented GPU is stopped when a job reaches the per-job limit (training keeps what it learned). Estimates come from provider prices and can differ slightly from your bill.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section {
            Stepper("Shut down an idle GPU after \(settings.cloudIdleMinutes) minutes", value: $settings.cloudIdleMinutes, in: 2...60)
            Toggle(isOn: $settings.cloudSecure) {
                Text("Use RunPod Secure Cloud")
                Text("Vetted data centers. Community Cloud is cheaper and runs on individual hosts\u{2019} machines.")
            }
            Toggle(isOn: $settings.cloudSendHuggingFaceToken) {
                Text("Let instances use my Hugging Face token")
                Text("Needed only for gated models (e.g. FLUX.1 [dev]). The token is passed to the instance you rent and is gone when it\u{2019}s terminated.")
            }
            LabeledContent("Worker image") {
                TextField("Worker image", text: $settings.cloudWorkerImage,
                          prompt: Text(appState.cloud.bundleWorkerImage.isEmpty ? "ghcr.io/owner/modelforge-worker:1.1.0" : appState.cloud.bundleWorkerImage))
                    .labelsHidden()
                    .accessibilityLabel("Remote worker image")
            }
        } header: {
            Text("Rented GPUs")
        } footer: {
            Text("ModelForge also stops instances it can\u{2019}t reach: each one shuts itself down a few minutes after the idle time above, and at launch you\u{2019}re offered to terminate any left running.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct CloudKeyRow: View {
    @Environment(AppState.self) private var appState
    let provider: CloudProviderKind
    @State private var draft = ""
    @State private var message: String?
    @State private var checking = false
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.title).font(.headline)
                if saved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                Spacer()
                Link("Get a key", destination: provider.keyPageURL).font(.caption)
            }
            Text(provider.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                SecureField(saved ? "Replace the saved key" : "API key", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(provider.title) API key")
                if checking { ProgressView().controlSize(.small) }
                Button("Save") { save() }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || checking)
                if saved {
                    Button("Remove", role: .destructive) {
                        try? appState.cloud.setKey(nil, for: provider)
                        saved = false
                        message = nil
                    }
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(message.hasPrefix("✓") ? Color.secondary : .orange) }
        }
        .padding(.vertical, 4)
        .onAppear { saved = appState.cloud.hasKey(provider) }
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        checking = true
        message = nil
        Task {
            defer { checking = false }
            do {
                let result = try await appState.cloud.validate(provider, key: key)
                try appState.cloud.setKey(key, for: provider)
                draft = ""
                saved = true
                message = "✓ \(result)"
                if provider == .runpod { await appState.cloud.refreshGPUPrices() }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
