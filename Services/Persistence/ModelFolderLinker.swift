import Foundation
import Observation

/// Links model folders that already exist on this Mac, such as ComfyUI's or A1111's `models`
/// folder (Phase 4, decision 3). Files are read where they are: never copied, moved or deleted.
/// Unlinking a folder only forgets its models. ModelForge doesn't depend on those apps; it only
/// uses their folder names as hints about what each file is.
nonisolated enum ModelFolderLinker {
    /// Descriptor tag recording the subfolder a linked file came from ("vae", "loras"…).
    static let hintTagPrefix = "modelforge:folder="
    /// Descriptor tag recording which linked folder a model came from.
    static let rootTagPrefix = "modelforge:linked-root="

    /// Subfolders whose names say what they hold (ComfyUI, A1111 and Forge layouts).
    static let knownSubfolders = ["checkpoints", "diffusion_models", "unet", "loras", "lora", "lycoris", "vae", "text_encoders", "clip",
                                  "controlnet", "upscale_models", "esrgan", "embeddings", "diffusers", "Stable-diffusion", "Lora",
                                  "VAE", "ESRGAN"]

    struct Candidate: Equatable, Sendable {
        var url: URL
        /// The known subfolder it was found in, lowercased ("vae"), or nil at the top level.
        var hint: String?
    }

    /// Model files and pipeline folders inside `root`. Reads directory listings only.
    static func scan(_ root: URL, maximumDepth: Int = 4) -> [Candidate] {
        let fm = FileManager.default
        var found: [Candidate] = []
        func isPipeline(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("model_index.json").path)
        }
        func walk(_ folder: URL, hint: String?, depth: Int) {
            guard depth <= maximumDepth, let items = try? fm.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isFolder = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isFolder {
                    if isPipeline(item) {
                        found.append(Candidate(url: item, hint: hint))
                    } else {
                        let name = item.lastPathComponent
                        let nextHint = hint ?? (knownSubfolders.contains(name) ? name.lowercased() : nil)
                        walk(item, hint: nextHint, depth: depth + 1)
                    }
                } else if WeightsLayoutResolver.isWeightFile(item.path) {
                    found.append(Candidate(url: item, hint: hint))
                }
            }
        }
        if isPipeline(root) { return [Candidate(url: root, hint: nil)] }
        walk(root, hint: knownSubfolders.contains(root.lastPathComponent) ? root.lastPathComponent.lowercased() : nil, depth: 0)
        return found
    }

    /// Normalizes A1111 names to the hint vocabulary the profiler knows.
    static func normalizedHint(_ hint: String?) -> String? {
        switch hint {
        case "stable-diffusion": return "checkpoints"
        case "lora", "lycoris": return "loras"
        case "esrgan": return "upscale_models"
        default: return hint
        }
    }
}

/// Keeps the linked folders in the Library: links new files, and reports what it did.
@MainActor
@Observable
final class LinkedFolders {
    private(set) var isScanning = false
    private(set) var lastResult: String?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let library: ModelLibrary
    @ObservationIgnored private let inspector: ModelWeightsInspector

    init(settings: AppSettings, library: ModelLibrary, inspector: ModelWeightsInspector) {
        self.settings = settings
        self.library = library
        self.inspector = inspector
    }

    var folders: [URL] { settings.linkedModelFolders }

    func add(_ folder: URL) async {
        guard !settings.linkedModelFolders.contains(folder) else { return }
        settings.linkedModelFolders.append(folder)
        await rescan()
    }

    /// Forgets the folder and the models linked from it. Their files stay where they are.
    func remove(_ folder: URL) {
        settings.linkedModelFolders.removeAll { $0 == folder }
        let tag = ModelFolderLinker.rootTagPrefix + folder.path
        for model in library.models where model.descriptor?.tags.contains(tag) == true {
            try? library.delete(model) // linked: only the record is removed (ModelLibrary.removesFiles is false)
        }
        lastResult = "Unlinked \u{201C}\(folder.lastPathComponent)\u{201D}. Its files weren\u{2019}t touched."
    }

    /// Links files in every linked folder that aren't in the Library yet. Files that disappeared
    /// are left in the Library and shown as missing by the file check.
    func rescan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        var added = 0, failed = 0
        for root in settings.linkedModelFolders {
            let candidates = await Task.detached(priority: .utility) { ModelFolderLinker.scan(root) }.value
            let known = Set(library.models.compactMap { $0.descriptor?.webURL?.standardizedFileURL.path })
            for candidate in candidates where !known.contains(candidate.url.standardizedFileURL.path) {
                if await link(candidate, root: root) { added += 1 } else { failed += 1 }
            }
        }
        lastResult = added == 0 && failed == 0 ? "Linked folders are up to date."
            : "Linked \(added) new model\(added == 1 ? "" : "s")." + (failed > 0 ? " \(failed) file\(failed == 1 ? "" : "s") couldn\u{2019}t be read." : "")
    }

    private func link(_ candidate: ModelFolderLinker.Candidate, root: URL) async -> Bool {
        guard var descriptor = try? LocalModelImporter.describe(candidate.url) else { return false }
        let base = LocalModelImporter.root(of: descriptor) ?? candidate.url.deletingLastPathComponent()
        let report = await inspector.report(for: descriptor, urlForFile: { $0.downloadURL ?? base.appendingPathComponent($0.path) }, headers: [:])
        guard let variant = report.variants.first else { return false }
        descriptor.architecture = report.architecture
        descriptor.task = report.architecture.mediaKind.map(LocalModelImporter.defaultTask(for:))
        descriptor.tags.append(ModelFolderLinker.rootTagPrefix + root.path)
        if let hint = ModelFolderLinker.normalizedHint(candidate.hint) { descriptor.tags.append(ModelFolderLinker.hintTagPrefix + hint) }
        let request = LocalModelImporter.request(descriptor: descriptor, variant: variant, architecture: report.architecture,
                                                 root: base, copyTo: nil)
        return (try? library.install(request, diskBytes: Int64(request.totalBytes))) != nil
    }
}
