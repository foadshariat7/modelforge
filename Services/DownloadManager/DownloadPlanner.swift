import Foundation
import CryptoKit

/// Everything needed to download and install one model version.
/// Persisted (as JSON) so queued and paused downloads survive relaunch.
nonisolated struct DownloadRequest: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var descriptor: ModelDescriptor
    var variant: WeightsVariant
    var architecture: ModelArchitecture
    /// Weight files plus the configs/tokenizers the pipeline needs.
    var files: [ModelFile]
    /// Model folder inside the storage location.
    var destination: URL
    var createdAt: Date
    /// Set when this download updates an installed model in place.
    var replacesInstalledID: String?

    var totalBytes: UInt64 { files.reduce(0) { $0 + $1.sizeBytes } }
    var installedID: String { InstalledModelID.make(descriptorID: descriptor.id, variantID: variant.id) }
}

nonisolated enum InstalledModelID {
    static func make(descriptorID: String, variantID: String) -> String { "\(descriptorID)#\(variantID)" }
}

nonisolated enum DownloadPlanner {
    /// Small supporting files are always needed (configs, tokenizers, scheduler).
    static let maxSupportFileSize: UInt64 = 50 * 1024 * 1024
    static let skippedExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "mp4", "mov", "wav", "mp3", "flac", "pdf"]
    static let skippedNames: Set<String> = [".gitattributes", "README.md", "readme.md"]

    /// Files to download for `variant`: its weights plus supporting files that
    /// belong to the same layout (for a pipeline: every small non-weight file
    /// outside export folders; for a single file: small root-level configs).
    static func files(for variant: WeightsVariant, in descriptor: ModelDescriptor) -> [ModelFile] {
        let weightPaths = Set(variant.files.map(\.path))
        let isPipeline = variant.id == "pipeline"
        let componentFolders = Set(variant.files.compactMap { $0.path.split(separator: "/").first.map(String.init) })

        let support = descriptor.files.filter { file in
            guard !weightPaths.contains(file.path),
                  !WeightsLayoutResolver.isWeightFile(file.path),
                  file.sizeBytes <= maxSupportFileSize,
                  !skippedNames.contains(file.fileName),
                  !skippedExtensions.contains((file.path as NSString).pathExtension.lowercased())
            else { return false }
            let parts = file.path.split(separator: "/").map(String.init)
            if parts.count == 1 { return true } // root-level configs (model_index.json, config.json, …)
            guard isPipeline else { return false }
            let folder = parts[0]
            if WeightsLayoutResolver.ignoredFolders.contains(folder.lowercased()) {
                // Tokenizers, schedulers and guiders are needed even though they hold no weights.
                return folder.hasPrefix("tokenizer") || ["scheduler", "guider", "feature_extractor"].contains(folder)
            }
            return componentFolders.contains(folder)
        }
        return (variant.files + support).filter(\.hasSafePath).sorted { $0.path < $1.path }
    }

    /// `<storage>/<source>/<owner>/<name>/<variant>`. Every version gets its own
    /// folder (the full pipeline uses `pipeline`) so deleting one never touches another.
    static func destination(storage: URL, descriptor: ModelDescriptor, variant: WeightsVariant) -> URL {
        var url = storage.appendingPathComponent(sanitize(descriptor.source.rawValue), isDirectory: true)
        for part in descriptor.sourceID.split(separator: "/") {
            url.appendPathComponent(sanitize(String(part)), isDirectory: true)
        }
        let identity = descriptor.id + "#" + variant.id
        let suffix = SHA256.hash(data: Data(identity.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return url.appendingPathComponent(sanitize(variant.id) + "-" + suffix, isDirectory: true)
    }

    static func sanitize(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "_" : cleaned
    }
}

// MARK: - Disk space

nonisolated enum DiskSpaceCheck: Equatable {
    case ok
    /// Fits, but leaves less than the headroom free.
    case tight(remainingBytes: UInt64)
    case insufficient(shortByBytes: UInt64)

    /// Keep this much free so macOS and other apps keep working.
    static let headroomBytes = UInt64(5 * ByteFormatting.gib)

    static func evaluate(requiredBytes: UInt64, availableBytes: UInt64) -> DiskSpaceCheck {
        if requiredBytes > availableBytes { return .insufficient(shortByBytes: requiredBytes - availableBytes) }
        let remaining = availableBytes - requiredBytes
        return remaining < headroomBytes ? .tight(remainingBytes: remaining) : .ok
    }
}

// MARK: - Hugging Face cache reuse

/// Finds files already in `~/.cache/huggingface/hub` and links them into the
/// library instead of downloading again.
///
/// Cache layout: `models--{owner}--{name}/snapshots/{revision}/{path}` are
/// symlinks into `blobs/`, where large (LFS) files are named by their SHA-256.
/// LFS files are matched by hash (any revision); small files only at the same revision.
nonisolated struct HuggingFaceCache: Sendable {
    let root: URL

    static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    init(root: URL = HuggingFaceCache.defaultRoot) {
        self.root = root
    }

    func repoFolder(_ repoID: String) -> URL {
        root.appendingPathComponent("models--" + repoID.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    /// A complete cached copy of `file`, or nil.
    func cachedFile(repoID: String, revision: String?, file: ModelFile) -> URL? {
        let fm = FileManager.default
        let repo = repoFolder(repoID)
        func matches(_ url: URL) -> Bool {
            let resolved = url.resolvingSymlinksInPath()
            guard !resolved.path.hasSuffix(".incomplete"),
                  let size = (try? fm.attributesOfItem(atPath: resolved.path))?[.size] as? NSNumber
            else { return false }
            return size.uint64Value == file.sizeBytes
        }
        if let sha = file.sha256 {
            let blob = repo.appendingPathComponent("blobs/\(sha)")
            if matches(blob) { return blob }
        }
        if let revision {
            let snapshot = repo.appendingPathComponent("snapshots/\(revision)/\(file.path)")
            if matches(snapshot) { return snapshot.resolvingSymlinksInPath() }
        }
        return nil
    }

    /// Places a cached file at `destination` without duplicating data:
    /// an APFS clone on the same volume, a symlink across volumes.
    static func link(cached: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        let sameVolume = volumeID(cached) != nil && volumeID(cached) == volumeID(destination.deletingLastPathComponent())
        if sameVolume {
            try fm.copyItem(at: cached, to: destination) // clonefile(2) on APFS: no extra space
        } else {
            try fm.createSymbolicLink(at: destination, withDestinationURL: cached)
        }
    }

    private static func volumeID(_ url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }
}
