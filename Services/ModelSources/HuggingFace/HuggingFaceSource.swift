import Foundation

/// Hugging Face Hub: search, metadata, and file URLs.
nonisolated struct HuggingFaceSource: ModelSource {
    let kind: ModelSourceKind = .huggingFace
    let http: HTTPClient
    let credentials: CredentialStore

    init(http: HTTPClient = URLSessionHTTPClient(), credentials: CredentialStore) {
        self.http = http
        self.credentials = credentials
    }

    // MARK: Search

    func search(_ query: ModelSearchQuery) async throws -> ModelSearchPage {
        try await page(at: HuggingFaceAPI.searchURL(for: query))
    }

    func nextPage(_ url: URL) async throws -> ModelSearchPage {
        try await page(at: url)
    }

    private func page(at url: URL) async throws -> ModelSearchPage {
        let (summaries, response) = try await http.getJSON([HuggingFaceAPI.ModelSummary].self, from: request(url))
        return ModelSearchPage(
            models: summaries.map(Self.descriptor(from:)),
            nextPage: HuggingFaceAPI.nextPageURL(fromLinkHeader: response.value(forHTTPHeaderField: "Link"))
        )
    }

    // MARK: Metadata

    func fetchMetadata(id: String) async throws -> ModelDescriptor {
        let (info, _) = try await http.getJSON(HuggingFaceAPI.ModelInfo.self, from: request(HuggingFaceAPI.modelInfoURL(repoID: id)))
        return Self.descriptor(from: info)
    }

    func fileURL(for descriptor: ModelDescriptor, file: ModelFile) -> URL {
        HuggingFaceAPI.resolveURL(repoID: descriptor.sourceID, revision: descriptor.revision ?? "main", path: file.path)
    }

    func requestHeaders() -> [String: String] {
        guard let token = credentials.huggingFaceToken, !token.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(token)"]
    }

    /// Checks a token and returns the account name it belongs to.
    func validate(token: String) async throws -> String {
        var request = URLRequest(url: HuggingFaceAPI.whoAmIURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (who, _) = try await http.getJSON(HuggingFaceAPI.WhoAmI.self, from: request)
        return who.name
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The token only ever goes to huggingface.co.
        if url.host == HuggingFaceAPI.baseURL.host {
            for (key, value) in requestHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        }
        return request
    }

    // MARK: Mapping

    static func descriptor(from summary: HuggingFaceAPI.ModelSummary) -> ModelDescriptor {
        let tags = summary.tags ?? []
        return ModelDescriptor(
            source: .huggingFace,
            sourceID: summary.id,
            name: displayName(for: summary.id),
            author: author(for: summary.id),
            task: summary.pipeline_tag.flatMap(ModelTask.init(rawValue:)),
            architecture: ArchitectureDetector.detect(pipelineClass: nil, repoID: summary.id, tags: tags),
            libraryName: summary.library_name,
            tags: tags,
            downloads: summary.downloads,
            likes: summary.likes,
            lastModified: summary.lastModified,
            gated: summary.gated?.status ?? .open,
            license: license(tags: tags, card: nil, repoID: summary.id, files: []),
            revision: nil,
            webURL: HuggingFaceAPI.webURL(repoID: summary.id),
            files: []
        )
    }

    static func descriptor(from info: HuggingFaceAPI.ModelInfo) -> ModelDescriptor {
        let tags = info.tags ?? []
        let files = (info.siblings ?? []).map {
            ModelFile(path: $0.rfilename, sizeBytes: $0.lfs?.size ?? $0.size ?? 0, sha256: $0.lfs?.sha256)
        }
        let pipelineClass = info.config?.diffusers?._class_name
        return ModelDescriptor(
            source: .huggingFace,
            sourceID: info.id,
            name: displayName(for: info.id),
            author: author(for: info.id),
            task: info.pipeline_tag.flatMap(ModelTask.init(rawValue:)),
            architecture: ArchitectureDetector.detect(pipelineClass: pipelineClass, repoID: info.id, tags: tags),
            libraryName: info.library_name,
            tags: tags,
            downloads: info.downloads,
            likes: info.likes,
            lastModified: info.lastModified,
            gated: info.gated?.status ?? .open,
            license: license(tags: tags, card: info.cardData, repoID: info.id, files: files),
            revision: info.sha,
            webURL: HuggingFaceAPI.webURL(repoID: info.id),
            files: files,
            pipelineClassName: pipelineClass
        )
    }

    static func displayName(for repoID: String) -> String {
        String(repoID.split(separator: "/").last ?? Substring(repoID))
    }

    static func author(for repoID: String) -> String? {
        repoID.contains("/") ? String(repoID.split(separator: "/").first!) : nil
    }

    /// License id from card data or `license:` tag; link from `license_link`,
    /// a LICENSE file in the repo, or the model page.
    static func license(tags: [String], card: HuggingFaceAPI.CardData?, repoID: String, files: [ModelFile]) -> LicenseInfo? {
        let identifier = card?.license?.value
            ?? tags.first { $0.hasPrefix("license:") }.map { String($0.dropFirst("license:".count)) }
        guard let identifier else { return nil }

        var url: URL?
        if let link = card?.license_link, !link.isEmpty {
            if let absolute = URL(string: link), absolute.scheme != nil {
                url = absolute
            } else {
                url = HuggingFaceAPI.baseURL.appendingPathComponent("\(repoID)/blob/main/\(link.trimmingCharacters(in: CharacterSet(charactersIn: "./")))")
            }
        } else if let file = files.first(where: { $0.fileName.uppercased().hasPrefix("LICENSE") }) {
            url = HuggingFaceAPI.baseURL.appendingPathComponent("\(repoID)/blob/main/\(file.path)")
        } else {
            url = HuggingFaceAPI.webURL(repoID: repoID)
        }
        let name = identifier == "other" ? (card?.license_name ?? identifier) : identifier
        return LicenseInfo(identifier: name, url: url)
    }
}
