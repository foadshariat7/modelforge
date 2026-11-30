import SwiftUI

/// Civitai API key: needed for models that require an account to download.
/// Validated against Civitai, stored in the Keychain.
struct CivitaiKeySection: View {
    @Environment(AppState.self) private var appState
    @State private var draft = ""
    @State private var status: Status = .unknown
    @State private var isWorking = false

    enum Status: Equatable {
        case unknown, none
        case signedIn(String)
        /// Saved, but Civitai couldn't be reached to check it.
        case unverified
        case error(String)
    }

    var body: some View {
        Section {
            switch status {
            case .signedIn, .unverified:
                LabeledContent("Civitai") {
                    HStack {
                        if case .signedIn(let name) = status {
                            Label("Signed in as \(name)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Label("Key saved (not verified)", systemImage: "key.fill").foregroundStyle(.secondary)
                        }
                        Button("Remove Key", role: .destructive) { save(nil) }
                            .disabled(isWorking)
                    }
                }
            default:
                LabeledContent("Civitai API key") {
                    HStack {
                        SecureField("API key", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                            .onSubmit { save(draft) }
                        Button("Save") { save(draft) }
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                    }
                }
                if case .error(let message) = status {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                }
            }
            if isWorking { ProgressView().controlSize(.small) }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Optional. Some Civitai models can only be downloaded with an account. The key is sent only to civitai.com and stored in your Keychain.")
                Link("Create an API key on Civitai", destination: URL(string: "https://civitai.com/user/account")!)
            }
            .foregroundStyle(.secondary)
        }
        .task { await loadStatus() }
    }

    private func loadStatus() async {
        guard let key = appState.credentials.civitaiKey else {
            status = .none
            return
        }
        do {
            status = .signedIn(try await appState.civitai.validate(key: key))
        } catch ModelSourceError.unauthorized {
            status = .error("Civitai no longer accepts your saved key. Create a new one and save it here.")
        } catch {
            status = .unverified
        }
    }

    private func save(_ value: String?) {
        isWorking = true
        Task {
            defer { isWorking = false }
            let key = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            do {
                if key.isEmpty {
                    try appState.credentials.set(nil, for: .civitai)
                    status = .none
                } else {
                    do {
                        let name = try await appState.civitai.validate(key: key)
                        try appState.credentials.set(key, for: .civitai)
                        status = .signedIn(name)
                    } catch ModelSourceError.unauthorized {
                        status = .error("Civitai didn\u{2019}t accept that key. Check that you copied all of it.")
                        return
                    } catch {
                        // Civitai unreachable: keep the key; downloads will tell if it's wrong.
                        try appState.credentials.set(key, for: .civitai)
                        status = .unverified
                    }
                }
                draft = ""
                NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
            } catch {
                status = .error(error.localizedDescription)
            }
        }
    }
}
