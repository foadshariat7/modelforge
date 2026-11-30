import Foundation

/// Configuration files for running single-file checkpoints (most Civitai
/// models, and `.safetensors` files imported from disk).
///
/// A single file holds the weights but not the pipeline's configs and
/// tokenizers. diffusers' `from_single_file` normally downloads those from the
/// family's reference repository at load time; the engine runs offline, so
/// ModelForge fetches them once (about 2–4 MB, pinned to a commit) and keeps
/// them in `Runtime/configs/<family>`.
nonisolated struct SingleFileConfigs: Sendable {
    struct Family: Sendable {
        var repoID: String
        var revision: String
        var pipelineClass: String
        var files: [String]
    }

    static func family(for architecture: ModelArchitecture) -> Family? {
        let tokenizer = ["merges.txt", "special_tokens_map.json", "tokenizer_config.json", "vocab.json"]
        switch architecture {
        case .sd15:
            return Family(repoID: "stable-diffusion-v1-5/stable-diffusion-v1-5", revision: "451f4fe16113bff5a5d2269ed5ad43b0592e9a14",
                          pipelineClass: "StableDiffusionPipeline",
                          files: ["model_index.json", "scheduler/scheduler_config.json", "text_encoder/config.json",
                                  "unet/config.json", "vae/config.json"] + tokenizer.map { "tokenizer/\($0)" })
        case .sdxl:
            return Family(repoID: "stabilityai/stable-diffusion-xl-base-1.0", revision: "462165984030d82259a11f4367a4eed129e94a7b",
                          pipelineClass: "StableDiffusionXLPipeline",
                          files: ["model_index.json", "scheduler/scheduler_config.json", "text_encoder/config.json",
                                  "text_encoder_2/config.json", "unet/config.json", "vae/config.json"]
                              + tokenizer.map { "tokenizer/\($0)" } + tokenizer.map { "tokenizer_2/\($0)" })
        default:
            return nil
        }
    }

    let root: URL
    let http: HTTPClient

    init(root: URL, http: HTTPClient = URLSessionHTTPClient()) {
        self.root = root
        self.http = http
    }

    func folder(for family: Family) -> URL {
        root.appendingPathComponent(DownloadPlanner.sanitize(family.repoID.replacingOccurrences(of: "/", with: "--")))
            .appendingPathComponent(family.revision)
    }

    func isReady(_ family: Family) -> Bool {
        let folder = folder(for: family)
        return family.files.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// The config folder for `family`, downloading missing files first.
    func ensure(_ family: Family) async throws -> URL {
        let folder = folder(for: family)
        if isReady(family) { return folder }
        for path in family.files where !FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path) {
            let url = HuggingFaceAPI.resolveURL(repoID: family.repoID, revision: family.revision, path: path)
            let (data, response) = try await http.send(URLRequest(url: url), maxBytes: 8 * 1024 * 1024)
            if let error = ModelSourceError.from(status: response.statusCode) { throw error }
            let destination = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        }
        return folder
    }
}
