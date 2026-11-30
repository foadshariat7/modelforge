import AppKit
import SwiftUI

/// A file or folder chosen with "Import…", described and ready to add.
struct ImportCandidate: Identifiable {
    let id = UUID()
    var descriptor: ModelDescriptor
    var root: URL

    /// Asks for a file or folder, then describes it. Returns nil if cancelled.
    @MainActor
    static func choose() throws -> ImportCandidate? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a model file (.safetensors, .gguf, .ckpt) or a model folder."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let descriptor = try LocalModelImporter.describe(url)
        return ImportCandidate(descriptor: descriptor, root: LocalModelImporter.root(of: descriptor) ?? url)
    }
}

/// Shows what a local model is and what it needs, then links or copies it into the library.
struct LocalImportSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let candidate: ImportCandidate

    @State private var report: WeightsReport?
    @State private var variantIndex = 0
    @State private var architecture: ModelArchitecture = .unknown
    @State private var copyIntoStorage = true
    @State private var acceptedPickleRisk = false
    @State private var isImporting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import \u{201C}\(candidate.descriptor.name)\u{201D}").font(.title3.weight(.semibold))
            if let report {
                details(report)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading model files\u{2026}").foregroundStyle(.secondary)
                }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isImporting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") { Task { await importModel() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canImport)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { await load() }
    }

    // MARK: Details

    @ViewBuilder
    private func details(_ report: WeightsReport) -> some View {
        let variant = report.variants[min(variantIndex, report.variants.count - 1)]
        let media = architecture.mediaKind
        Form {
            if report.variants.count > 1 {
                Picker("Version", selection: $variantIndex) {
                    ForEach(report.variants.indices, id: \.self) { Text(report.variants[$0].label).tag($0) }
                }
            }
            Picker("Model family", selection: $architecture) {
                ForEach(ModelArchitecture.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .help("Detected from the files. Change it if it\u{2019}s wrong.")
            if variant.isLoRA {
                LabeledContent("Kind", value: "LoRA (adds a style or subject to a base model)")
            } else if media != nil {
                LabeledContent("Memory to run") {
                    let estimate = MemoryEstimator.estimate(variant: variant, architecture: architecture, mediaKind: media,
                                                            settings: .defaults(for: architecture, mediaKind: media, modelName: candidate.descriptor.name))
                    MemoryRequirementView(estimate: estimate, budget: appState.memoryBudget)
                }
            }
            LabeledContent("Files", value: "\(variant.files.count) \u{00B7} \(ByteFormatting.string(variant.diskBytes))")
            LabeledContent("Location") {
                Text(candidate.root.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            Picker("Add by", selection: $copyIntoStorage) {
                Text(sameVolume ? "Copying into ModelForge\u{2019}s folder (no extra space on this disk)" : "Copying into ModelForge\u{2019}s folder").tag(true)
                Text("Linking: keep the files where they are").tag(false)
            }
            .pickerStyle(.radioGroup)
            Text(copyIntoStorage
                 ? "The copy is independent of the original. Removing it from the Library moves only the copy to the Trash."
                 : "The Library points at your files. Removing it from the Library never deletes them; moving or renaming them breaks the link.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if variant.format.canExecuteCode {
                Toggle(isOn: $acceptedPickleRisk) {
                    Text("I trust where this file came from. Pickle files (.ckpt, .bin, .pt) can run code on this Mac when loaded.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.orange)
            }
            ForEach(variant.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .frame(minHeight: 260)
    }

    private var currentVariant: WeightsVariant? {
        guard let report, !report.variants.isEmpty else { return nil }
        return report.variants[min(variantIndex, report.variants.count - 1)]
    }

    private var canImport: Bool {
        guard let variant = currentVariant, !isImporting else { return false }
        return !variant.format.canExecuteCode || acceptedPickleRisk
    }

    private var sameVolume: Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey]
        let a = (try? candidate.root.resourceValues(forKeys: keys))?.volumeIdentifier as? NSObject
        let storage = appState.settings.storageDirectory
        try? FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let b = (try? storage.resourceValues(forKeys: keys))?.volumeIdentifier as? NSObject
        return a != nil && a == b
    }

    // MARK: Actions

    private func load() async {
        let descriptor = candidate.descriptor
        let root = candidate.root
        let result = await appState.weightsInspector.report(
            for: descriptor, urlForFile: { $0.downloadURL ?? root.appendingPathComponent($0.path) }, headers: [:])
        guard !result.variants.isEmpty else {
            errorMessage = "No model weights found here."
            return
        }
        report = result
        architecture = result.architecture
        copyIntoStorage = sameVolume
    }

    private func importModel() async {
        guard let variant = currentVariant else { return }
        isImporting = true
        defer { isImporting = false }
        var descriptor = candidate.descriptor
        descriptor.architecture = architecture
        descriptor.task = architecture.mediaKind.map(LocalModelImporter.defaultTask(for:))
        let request = LocalModelImporter.request(descriptor: descriptor, variant: variant, architecture: architecture,
                                                 root: candidate.root, copyTo: copyIntoStorage ? appState.settings.storageDirectory : nil)
        do {
            let size: Int64
            if copyIntoStorage {
                try await LocalModelImporter.copyFiles(of: request, from: candidate.root)
                let folder = request.destination
                size = await Task.detached { ModelLibrary.allocatedSize(of: folder) }.value
            } else {
                // Only this model's files: a linked file's folder may hold much else.
                size = Int64(request.totalBytes)
            }
            try appState.library.install(request, diskBytes: size)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
