import Foundation

/// Search parameters common to all sources. Sources ignore what they don't support.
nonisolated struct ModelSearchQuery: Equatable, Sendable {
    enum Sort: String, CaseIterable, Identifiable, Sendable {
        case downloads, likes, trending, recent
        var id: String { rawValue }
        var title: String {
            switch self {
            case .downloads: return "Most Downloaded"
            case .likes: return "Most Liked"
            case .trending: return "Trending"
            case .recent: return "Recently Updated"
            }
        }
    }

    enum Library: String, CaseIterable, Identifiable, Sendable {
        case any, diffusers, mlx, gguf, transformers, lora
        var id: String { rawValue }
        var title: String {
            switch self {
            case .any: return "Any Library"
            case .diffusers: return "Diffusers"
            case .mlx: return "MLX"
            case .gguf: return "GGUF"
            case .transformers: return "Transformers"
            case .lora: return "LoRA"
            }
        }
    }

    var text: String = ""
    var task: ModelTask? = .textToImage
    var library: Library = .any
    var sort: Sort = .downloads
    var limit: Int = 30
}

nonisolated struct ModelSearchPage: Sendable {
    var models: [ModelDescriptor]
    /// Opaque continuation for the next page; `nil` when there are no more results.
    var nextPage: URL?
}

/// A place models come from. Implementations: `HuggingFaceSource` (Milestone 2);
/// Civitai, URL and local sources arrive in Milestone 8.
nonisolated protocol ModelSource: Sendable {
    var kind: ModelSourceKind { get }

    func search(_ query: ModelSearchQuery) async throws -> ModelSearchPage
    func nextPage(_ url: URL) async throws -> ModelSearchPage
    /// Full metadata including the file list (sizes, hashes) at a fixed revision.
    func fetchMetadata(id: String) async throws -> ModelDescriptor
    func listFiles(id: String) async throws -> [ModelFile]
    /// URL to fetch a file's bytes (used for header range reads now, downloads in Milestone 3).
    func fileURL(for descriptor: ModelDescriptor, file: ModelFile) -> URL
    /// Headers needed to access files (e.g. an access token), scoped to this source's host.
    func requestHeaders() -> [String: String]
    func download(id: String, files: [ModelFile], to destination: URL) async throws
}

extension ModelSource {
    func listFiles(id: String) async throws -> [ModelFile] {
        try await fetchMetadata(id: id).files
    }

    func download(id: String, files: [ModelFile], to destination: URL) async throws {
        // TODO(Milestone 3): DownloadManager (parallel, resumable, checksum-verified).
        throw ModelSourceError.notImplemented("Downloads arrive in Milestone 3.")
    }
}
