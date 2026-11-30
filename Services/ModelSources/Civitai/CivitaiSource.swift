import Foundation

/// Civitai: community checkpoints and LoRAs.
///
/// Each descriptor is one model *version* (`sourceID` "<model id>/<version id>"),
/// so the library keeps versions apart and the detail view can switch between
/// them (`ModelDescriptor.versions`). Models marked NSFW are never listed.
nonisolated struct CivitaiSource: ModelSource {
    let kind: ModelSourceKind = .civitai
    let http: HTTPClient
    let credentials: CredentialStore

    init(http: HTTPClient = URLSessionHTTPClient(), credentials: CredentialStore) {
        self.http = http
        self.credentials = credentials
    }

    // MARK: Search

    func search(_ query: ModelSearchQuery) async throws -> ModelSearchPage {
        // Civitai has almost no audio models; don't show unrelated results.
        if query.task?.mediaKind == .audio { return ModelSearchPage(models: [], nextPage: nil) }
        return try await page(at: CivitaiAPI.searchURL(for: query), task: query.task)
    }

    func nextPage(_ url: URL) async throws -> ModelSearchPage {
        let task = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "baseModels" } == true
            ? ModelTask.textToVideo : nil
        return try await page(at: url, task: task)
    }

    private func page(at url: URL, task: ModelTask?) async throws -> ModelSearchPage {
        let (page, _) = try await http.getJSON(CivitaiAPI.Page.self, from: request(url))
        let models = page.items
            .filter { $0.nsfw != true }
            .compactMap { model in model.modelVersions.first.flatMap { Self.descriptor(model: model, version: $0) } }
            .filter { descriptor in
                guard let wanted = task?.mediaKind, let kind = descriptor.architecture.mediaKind else { return true }
                return wanted == kind
            }
        return ModelSearchPage(models: models, nextPage: page.metadata?.nextPage.flatMap(URL.init(string:)))
    }

    // MARK: Metadata

    /// `id` is "<model id>/<version id>" or just "<model id>" (latest version).
    func fetchMetadata(id: String) async throws -> ModelDescriptor {
        let parts = id.split(separator: "/").compactMap { Int($0) }
        guard let modelID = parts.first else { throw ModelSourceError.notFound }
        let (model, _) = try await http.getJSON(CivitaiAPI.Model.self, from: request(CivitaiAPI.modelURL(id: modelID)))
        guard model.nsfw != true else { throw ModelSourceError.notFound }
        let version = parts.count > 1 ? model.modelVersions.first { $0.id == parts[1] } : model.modelVersions.first
        guard let version, let descriptor = Self.descriptor(model: model, version: version) else { throw ModelSourceError.notFound }
        return descriptor
    }

    func fileURL(for descriptor: ModelDescriptor, file: ModelFile) -> URL {
        if let url = file.downloadURL { return url }
        let versionID = descriptor.sourceID.split(separator: "/").last.flatMap { Int($0) } ?? 0
        return CivitaiAPI.downloadURL(versionID: versionID)
    }

    /// The API key goes only to civitai.com (and is removed on redirects to the CDN).
    func requestHeaders() -> [String: String] {
        guard let key = credentials.civitaiKey, !key.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(key)"]
    }

    /// Checks an API key against an endpoint that requires one.
    func validate(key: String) async throws -> String {
        var request = URLRequest(url: CivitaiAPI.baseURL.appendingPathComponent("api/v1/me"))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.send(request, maxBytes: 64 * 1024)
        if let error = ModelSourceError.from(status: response.statusCode) { throw error }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let name = object?["username"] as? String else { throw ModelSourceError.unauthorized }
        return name
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if url.host == CivitaiAPI.baseURL.host {
            for (key, value) in requestHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        }
        return request
    }

    // MARK: Mapping

    /// Weight file kinds ModelForge downloads ("Diffusers" files are zip archives, so they're skipped).
    static let usableFormats: Set<String> = ["safetensor", "safetensors", "pickletensor", "gguf"]

    static func descriptor(model: CivitaiAPI.Model, version: CivitaiAPI.Version) -> ModelDescriptor? {
        let architecture = CivitaiAPI.architecture(baseModel: version.baseModel)
        var seenNames = Set<String>()
        let files: [ModelFile] = (version.files ?? []).compactMap { file in
            guard ["model", "pruned model"].contains((file.type ?? "model").lowercased()),
                  usableFormats.contains((file.metadata?.format ?? "safetensor").lowercased()) else { return nil }
            var name = DownloadPlanner.sanitize(file.name)
            if !seenNames.insert(name).inserted, let id = file.id { name = "\(id)-\(name)" }
            let size = UInt64(((file.sizeKB ?? 0) * 1024).rounded())
            return ModelFile(path: name, sizeBytes: size, sha256: file.hashes?["SHA256"]?.lowercased(),
                             downloadURL: file.downloadUrl.flatMap(URL.init(string:)))
        }
        var tags = model.tags ?? []
        if let family = CivitaiAPI.familyTag(architecture) { tags.append(family) }
        if let type = model.type { tags.append("civitai:\(type.lowercased())") }
        let isLoRA = ["lora", "locon", "dora"].contains((model.type ?? "").lowercased())
        if isLoRA { tags.append("lora") }

        let task: ModelTask?
        switch architecture.mediaKind {
        case .video?: task = (version.baseModel ?? "").lowercased().contains("i2v") ? .imageToVideo : .textToVideo
        case .image?: task = .textToImage
        default: task = nil
        }
        let preview = (version.images ?? [])
            .first { ($0.nsfwLevel ?? 99) <= 1 && ($0.type ?? "image") == "image" }
            .flatMap { URL(string: $0.url) }
        let versions = model.modelVersions.map {
            ModelVersionRef(id: "\(model.id)/\($0.id)", name: $0.name, baseModel: $0.baseModel)
        }
        return ModelDescriptor(
            source: .civitai,
            sourceID: "\(model.id)/\(version.id)",
            name: model.name,
            author: model.creator?.username,
            task: task,
            architecture: architecture,
            libraryName: nil,
            tags: tags,
            downloads: model.stats?.downloadCount,
            likes: model.stats?.thumbsUpCount,
            lastModified: version.publishedAt,
            gated: (version.availability ?? "Public") == "EarlyAccess" ? .manual : .open,
            // Civitai licenses are per model (permissions plus the base model's license); link to the page.
            license: LicenseInfo(identifier: "civitai", url: CivitaiAPI.webURL(modelID: model.id, versionID: version.id)),
            revision: String(version.id),
            webURL: CivitaiAPI.webURL(modelID: model.id, versionID: version.id),
            files: files,
            versions: versions,
            previewImageURL: preview,
            triggerWords: (version.trainedWords ?? []).isEmpty ? nil : version.trainedWords
        )
    }
}
