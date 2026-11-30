import SwiftUI

/// Uploads a trained LoRA to the user's own Hugging Face account, after saying exactly what goes where.
struct HuggingFaceUploadSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let run: TrainingRun
    @State private var name = ""
    @State private var isPrivate = true
    @State private var status: String?
    @State private var result: URL?
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        let token = appState.credentials.huggingFaceToken
        VStack(alignment: .leading, spacing: 16) {
            Text("Upload to Hugging Face").font(.title2.weight(.semibold))
            Form {
                TextField("Repository name", text: $name)
                Toggle("Private (only you can see it)", isOn: $isPrivate)
                LabeledContent("Uploads") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(appState.training.loraFile(of: run)?.lastPathComponent ?? "the LoRA file")
                        Text("README.md (model card: base model, trigger word, settings)").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
            }
            .formStyle(.grouped)
            .disabled(task != nil || result != nil)
            Text("This sends the LoRA file and a model card to huggingface.co under your account, using your saved token. Your training pictures, captions and samples are not uploaded. Make sure sharing it is allowed by the base model\u{2019}s license and fair to anyone shown in your pictures.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if token == nil {
                Label("Add a Hugging Face token with write access in Settings \u{2192} Hugging Face first.", systemImage: "key")
                    .foregroundStyle(.orange)
            }
            if let status, result == nil, errorMessage == nil {
                HStack { ProgressView().controlSize(.small); Text(status) }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let result {
                Label { Link(result.absoluteString, destination: result) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            HStack {
                Spacer()
                if result != nil {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Upload") { upload(token: token ?? "") }
                        .keyboardShortcut(.defaultAction)
                        .disabled(token == nil || task != nil || !HuggingFaceUploader.isValidRepoName(name))
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { if name.isEmpty { name = run.config?.fileStem ?? "lora" } }
    }

    private func upload(token: String) {
        guard let config = run.config, let file = appState.training.loraFile(of: run) else {
            errorMessage = "The LoRA file is missing from the Library."
            return
        }
        errorMessage = nil
        let base = appState.library.model(id: run.baseModelID)?.descriptor
        let card = HuggingFaceUploader.modelCard(
            name: config.name, trigger: config.trigger, baseModelName: run.baseModelName,
            baseRepoID: base?.source == .huggingFace ? base?.sourceID : nil, architecture: run.architecture,
            rank: config.memory.loraRank, steps: run.step, fileName: file.lastPathComponent)
        let readme = FileManager.default.temporaryDirectory.appendingPathComponent("ModelForge-README-\(UUID().uuidString).md")
        let name = self.name, isPrivate = self.isPrivate
        task = Task {
            defer { try? FileManager.default.removeItem(at: readme); task = nil }
            do {
                try Data(card.utf8).write(to: readme)
                let uploader = HuggingFaceUploader(token: token)
                result = try await uploader.upload(
                    name: name, isPrivate: isPrivate,
                    files: [.init(pathInRepo: file.lastPathComponent, source: file), .init(pathInRepo: "README.md", source: readme)],
                    message: "Upload \(config.name) LoRA from ModelForge") { text in
                        Task { @MainActor in status = text }
                    }
            } catch is CancellationError {
                status = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
