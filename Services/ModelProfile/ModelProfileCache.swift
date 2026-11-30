import Foundation

/// Profiles of installed models, computed once per model version. Building one reads a few small
/// files and at most one safetensors header, so the app warms the cache in the background at launch
/// and every later lookup is a dictionary read.
nonisolated final class ModelProfileCache: @unchecked Sendable {
    static let shared = ModelProfileCache()

    private let lock = NSLock()
    private var profiles: [String: ModelProfile] = [:]

    /// Same model, same files: same profile. A new revision or variant gets a new key.
    static func key(id: String, variant: WeightsVariant, folder: URL) -> String {
        "\(id)|\(variant.id)|\(variant.diskBytes)|\(folder.path)"
    }

    func profile(key: String, build: () -> ModelProfile) -> ModelProfile {
        lock.lock()
        if let cached = profiles[key] { lock.unlock(); return cached }
        lock.unlock()
        let made = build()
        lock.lock()
        profiles[key] = made
        lock.unlock()
        return made
    }

    func removeAll() {
        lock.lock()
        profiles = [:]
        lock.unlock()
    }
}

nonisolated extension RunnableModel {
    /// Offered where a model is chosen: not a LoRA, VAE, text encoder or other add-on.
    var isSelectableBaseModel: Bool { !isLoRA && profile.category.isBaseModel }

    /// For a LoRA: the family it fits (detected from its tensors when possible).
    var loraBase: ModelArchitecture { profile.baseArchitecture ?? architecture }

    /// LoRAs that fit this model, or whose family is unknown.
    func fits(lora: RunnableModel) -> Bool {
        let base = lora.loraBase
        return base == .unknown || architecture == .unknown || base == architecture
    }

    /// A standalone VAE (Phase 5) that can decode for this model, or nil with the reason.
    func vaeProblem(_ vae: RunnableModel) -> String? {
        ModelCompatibility.vaeCheck(vae: vae.profile, model: architecture)
    }

    /// An embedding that fits this model's text encoder, or the reason it doesn't.
    func embeddingProblem(_ embedding: RunnableModel) -> String? {
        ModelCompatibility.embeddingCheck(embedding: embedding.profile, model: architecture)
    }

    func controlNetProblem(_ controlNet: RunnableModel) -> String? {
        ModelCompatibility.controlNetCheck(name: controlNet.name, base: controlNet.profile.baseArchitecture, model: architecture)
    }

    /// This VAE as the engine loads it: its folder, and the file when it's a single file.
    var vaeSelection: VAESelection {
        let fm = FileManager.default
        let isFolder = fm.fileExists(atPath: folder.appendingPathComponent("config.json").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("vae/config.json").path)
        let file = isFolder ? nil : variant.files.first { WeightsLayoutResolver.isWeightFile($0.path) }?.path
        return VAESelection(id: id, name: name, folder: folder, singleFile: file,
                            architecture: profile.baseArchitecture ?? .unknown, sizeBytes: variant.diskBytes)
    }

    /// This embedding as the engine loads it.
    var embeddingSelection: EmbeddingSelection? {
        guard let file = variant.files.first(where: { WeightsLayoutResolver.isWeightFile($0.path) || $0.path.hasSuffix(".pt") }) else { return nil }
        let stem = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        return EmbeddingSelection(id: id, name: name, path: folder.appendingPathComponent(file.path),
                                  token: EmbeddingSelection.token(for: stem), sizeBytes: variant.diskBytes)
    }

    /// What this model is, from its files (cached).
    var profile: ModelProfile {
        ModelProfileCache.shared.profile(key: ModelProfileCache.key(id: id, variant: variant, folder: folder)) {
            var inputs = ProfileInputs(id: id, name: name, variant: variant)
            inputs.architecture = architecture
            inputs.task = task
            inputs.read(folder: folder)
            return ModelProfiler.profile(inputs)
        }
    }
}

extension InstalledModel {
    /// The full profile, with source metadata (license, tags) as well as the files. Nil when the
    /// record can't be decoded.
    var profile: ModelProfile? {
        guard let variant, let descriptor else { return nil }
        let id = self.id, folder = folderURL, architecture = self.architecture
        let hint = descriptor.tags.first { $0.hasPrefix(ModelFolderLinker.hintTagPrefix) }
            .map { String($0.dropFirst(ModelFolderLinker.hintTagPrefix.count)) }
        return ModelProfileCache.shared.profile(key: "full|" + ModelProfileCache.key(id: id, variant: variant, folder: folder)) {
            var inputs = ProfileInputs(descriptor: descriptor, variant: variant, id: id, architecture: architecture)
            inputs.folderHint = hint
            inputs.read(folder: folder)
            return ModelProfiler.profile(inputs)
        }
    }
}
