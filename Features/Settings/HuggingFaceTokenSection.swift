import SwiftUI

/// Hugging Face access token: validated against the Hub, stored in the Keychain.
struct HuggingFaceTokenSection: View {
    @Environment(AppState.self) private var appState
    @State private var draft = ""
    @State private var status: Status = .unknown
    @State private var isWorking = false

    enum Status: Equatable {
        case unknown
        case none
        case signedIn(String)
        case error(String)
    }

    var body: some View {
        Section {
            switch status {
            case .signedIn(let name):
                LabeledContent("Hugging Face") {
                    HStack {
                        Label("Signed in as \(name)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Button("Remove Token", role: .destructive) { save(nil) }
                            .disabled(isWorking)
                    }
                }
            default:
                LabeledContent("Access token") {
                    HStack {
                        SecureField("hf_\u{2026}", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                            .onSubmit { save(draft) }
                        Button("Save") { save(draft) }
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                    }
                }
                if case .error(let message) = status {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                }
            }
            if isWorking { ProgressView().controlSize(.small) }
        } header: {
            Text("Accounts")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Optional. A read-only token lets ModelForge show exact estimates for gated models you\u{2019}ve accepted, and gives higher rate limits. It\u{2019}s stored in your Keychain.")
                Link("Create a token on Hugging Face", destination: URL(string: "https://huggingface.co/settings/tokens")!)
            }
            .foregroundStyle(.secondary)
        }
        .task { await loadStatus() }
    }

    private func loadStatus() async {
        guard let token = appState.credentials.huggingFaceToken else {
            status = .none
            return
        }
        do {
            status = .signedIn(try await appState.huggingFace.validate(token: token))
        } catch {
            status = .error("Your saved token couldn\u{2019}t be verified: \(error.localizedDescription)")
        }
    }

    private func save(_ value: String?) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                if let value, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                    let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = try await appState.huggingFace.validate(token: token)
                    try appState.credentials.set(token, for: .huggingFace)
                    status = .signedIn(name)
                } else {
                    try appState.credentials.set(nil, for: .huggingFace)
                    status = .none
                }
                draft = ""
                NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
            } catch ModelSourceError.unauthorized {
                status = .error("Hugging Face didn\u{2019}t accept that token. Check that you copied all of it.")
            } catch {
                status = .error(error.localizedDescription)
            }
        }
    }
}
