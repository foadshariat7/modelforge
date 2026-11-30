import CryptoKit
import Foundation

/// Adds model files that are already on this Mac: a single checkpoint
/// (.safetensors, .gguf, .ckpt…), a diffusers pipeline folder, or a
/// transformers model folder.
///
/// Two ways to add one:
/// - **Link** (keep it where it is): the library points at the original files.
///   Removing it from the library never deletes them.
/// - **Copy** into ModelForge's storage. On the same APFS volume the copy is a
///   clone, so it takes no extra space until either copy changes.
nonisolated enum LocalModelImporter {
    /// Tag on descriptors of linked (not copied) models.
    static let linkedTag = "modelforge:linked"

    enum ImportError: LocalizedError, Equatable {
        case noModelFiles
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .noModelFiles:
                return "No model files found. Choose a .safetensors, .gguf or .ckpt file, or a folder containing a model (for example one with model_index.json)."
            case .unreadable(let detail): return "The files couldn\u{2019}t be read: \(detail)"
            }
        }
    }

    /// Lists a file or folder as a descriptor whose files point at the originals (`file://`).
    static func describe(_ url: URL) throws -> ModelDescriptor {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ImportError.unreadable(url.path) }
        let root = isFolder.boolValue ? url : url.deletingLastPathComponent()

        var files: [ModelFile] = []
        if isFolder.boolValue {
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                throw ImportError.unreadable(url.path)
            }
            for case let file as URL in enumerator {
                let values = try? file.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true else { continue }
                let relative = String(file.standardizedFileURL.path.dropFirst(url.standardizedFileURL.path.count + 1))
                files.append(ModelFile(path: relative, sizeBytes: UInt64(values?.fileSize ?? 0), sha256: nil, downloadURL: file))
                if files.count > 5000 { break } // not a model folder
            }
        } else {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            files = [ModelFile(path: url.lastPathComponent, sizeBytes: size, sha256: nil, downloadURL: url)]
        }
        guard files.contains(where: { WeightsLayoutResolver.isWeightFile($0.path) }) else { throw ImportError.noModelFiles }

        let name = isFolder.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        let pipelineClass = pipelineClassName(in: root, isFolder: isFolder.boolValue)
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .now
        let architecture = ArchitectureDetector.detect(pipelineClass: pipelineClass, repoID: name, tags: [])
        return ModelDescriptor(
            source: .local,
            sourceID: "\(DownloadPlanner.sanitize(name))-\(digest)",
            name: name,
            author: nil,
            task: architecture.mediaKind.map(defaultTask(for:)),
            architecture: architecture,
            libraryName: isFolder.boolValue && fm.fileExists(atPath: root.appendingPathComponent("model_index.json").path) ? "diffusers" : nil,
            tags: [],
            downloads: nil,
            likes: nil,
            lastModified: modified,
            gated: .open,
            license: LicenseInfo(identifier: "unknown", url: nil),
            // Changes when the files change, so cached estimates refresh.
            revision: "\(digest)-\(Int(modified.timeIntervalSince1970))",
            webURL: url,
            files: files.sorted { $0.path < $1.path },
            pipelineClassName: pipelineClass
        )
    }

    static func defaultTask(for media: MediaKind) -> ModelTask {
        switch media {
        case .image: return .textToImage
        case .video: return .textToVideo
        case .audio: return .textToAudio
        }
    }

    /// `_class_name` from model_index.json, or the first `architectures` entry of a transformers config.json.
    static func pipelineClassName(in root: URL, isFolder: Bool) -> String? {
        guard isFolder else { return nil }
        for name in ["model_index.json", "config.json"] {
            guard let data = try? Data(contentsOf: root.appendingPathComponent(name)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let className = object["_class_name"] as? String { return className }
            if let architectures = object["architectures"] as? [String], let first = architectures.first { return first }
            if let modelType = object["model_type"] as? String { return modelType }
        }
        return nil
    }

    /// The install request for `variant`: linked in place, or copied into `storage`.
    static func request(descriptor: ModelDescriptor, variant: WeightsVariant, architecture: ModelArchitecture,
                        root: URL, copyTo storage: URL?) -> DownloadRequest {
        var descriptor = descriptor
        if storage == nil { descriptor.tags.append(linkedTag) }
        let files = DownloadPlanner.files(for: variant, in: descriptor)
        return DownloadRequest(
            id: UUID(), descriptor: descriptor, variant: variant, architecture: architecture, files: files,
            destination: storage.map { DownloadPlanner.destination(storage: $0, descriptor: descriptor, variant: variant) } ?? root,
            createdAt: .now, replacesInstalledID: nil
        )
    }

    /// Copies (clones) the request's files from `root` into its destination. Runs off the main thread.
    static func copyFiles(of request: DownloadRequest, from root: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            for file in request.files {
                let source = file.downloadURL ?? root.appendingPathComponent(file.path)
                let destination = request.destination.appendingPathComponent(file.path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: source, to: destination) // clonefile(2) on APFS
            }
        }.value
    }

    /// The folder a descriptor's files are relative to.
    static func root(of descriptor: ModelDescriptor) -> URL? {
        guard let url = descriptor.webURL, url.isFileURL else { return nil }
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        return isFolder.boolValue ? url : url.deletingLastPathComponent()
    }
}

/// The `ModelSource` for local files: nothing to search; files are read where they are.
nonisolated struct LocalModelSource: ModelSource {
    let kind: ModelSourceKind = .local

    func search(_ query: ModelSearchQuery) async throws -> ModelSearchPage { ModelSearchPage(models: [], nextPage: nil) }
    func nextPage(_ url: URL) async throws -> ModelSearchPage { ModelSearchPage(models: [], nextPage: nil) }
    func fetchMetadata(id: String) async throws -> ModelDescriptor {
        throw ModelSourceError.notImplemented("Import the files again to refresh a local model.")
    }
    func fileURL(for descriptor: ModelDescriptor, file: ModelFile) -> URL {
        file.downloadURL ?? LocalModelImporter.root(of: descriptor)?.appendingPathComponent(file.path) ?? URL(fileURLWithPath: file.path)
    }
    func requestHeaders() -> [String: String] { [:] }
}
