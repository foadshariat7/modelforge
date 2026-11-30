import CryptoKit
import Foundation

/// A model file at a direct HTTPS link (any server, no catalogue).
///
/// The descriptor is built once from the link (`describe`); there's nothing to
/// search. Files have no published checksum, so the download is verified by
/// size only and its SHA-256 is computed afterwards.
nonisolated struct URLModelSource: ModelSource {
    let kind: ModelSourceKind = .url
    let http: HTTPClient

    init(http: HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    func search(_ query: ModelSearchQuery) async throws -> ModelSearchPage { ModelSearchPage(models: [], nextPage: nil) }
    func nextPage(_ url: URL) async throws -> ModelSearchPage { ModelSearchPage(models: [], nextPage: nil) }

    func fetchMetadata(id: String) async throws -> ModelDescriptor {
        throw ModelSourceError.notImplemented("Models added from a link can\u{2019}t be refreshed. Add the link again to update it.")
    }

    func fileURL(for descriptor: ModelDescriptor, file: ModelFile) -> URL {
        file.downloadURL ?? descriptor.webURL ?? URL(string: "about:blank")!
    }

    func requestHeaders() -> [String: String] { [:] }

    enum LinkError: LocalizedError, Equatable {
        case notHTTPS
        case notAModelFile(String)

        var errorDescription: String? {
            switch self {
            case .notHTTPS: return "Only secure (https://) links are supported."
            case .notAModelFile(let name):
                return "\u{201C}\(name)\u{201D} doesn\u{2019}t look like a model file. ModelForge can add .safetensors, .gguf, .ckpt, .pt and .bin files, or Hugging Face and Civitai model pages."
            }
        }
    }

    /// Reads a link's file name and size without downloading it.
    func describe(_ url: URL) async throws -> ModelDescriptor {
        guard url.scheme?.lowercased() == "https", let host = url.host else { throw LinkError.notHTTPS }
        let (size, suggestedName) = try await probe(url)
        let name = [suggestedName, url.lastPathComponent].compactMap { $0 }
            .first { WeightsLayoutResolver.isWeightFile($0) } ?? suggestedName ?? url.lastPathComponent
        guard WeightsLayoutResolver.isWeightFile(name) else { throw LinkError.notAModelFile(name) }
        let fileName = DownloadPlanner.sanitize(name)
        let stem = (fileName as NSString).deletingPathExtension
        // A short hash keeps two different links with the same file name apart.
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return ModelDescriptor(
            source: .url,
            sourceID: "\(DownloadPlanner.sanitize(host))/\(stem)-\(digest)",
            name: stem,
            author: host,
            task: nil,
            architecture: ArchitectureDetector.fromNames(repoID: stem, tags: []) ?? .unknown,
            libraryName: nil,
            tags: [],
            downloads: nil,
            likes: nil,
            lastModified: nil,
            gated: .open,
            license: LicenseInfo(identifier: "unknown", url: nil),
            revision: digest,
            webURL: url,
            files: [ModelFile(path: fileName, sizeBytes: size ?? 0, sha256: nil, downloadURL: url)]
        )
    }

    /// Size and server-suggested file name: HEAD first, then a 1-byte range request.
    private func probe(_ url: URL) async throws -> (UInt64?, String?) {
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        // No size guard: a HEAD response has no body, and its length is the file's.
        if let (_, response) = try? await http.send(head, maxBytes: nil), (200..<300).contains(response.statusCode),
           response.expectedContentLength > 0 {
            return (UInt64(response.expectedContentLength), Self.fileName(fromContentDisposition: response.value(forHTTPHeaderField: "Content-Disposition")))
        }
        var ranged = URLRequest(url: url)
        ranged.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, response) = try await http.send(ranged, maxBytes: 1)
        if let error = ModelSourceError.from(status: response.statusCode) { throw error }
        let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { UInt64($0) }
        return (total, Self.fileName(fromContentDisposition: response.value(forHTTPHeaderField: "Content-Disposition")))
    }

    /// `attachment; filename="a b.safetensors"` or `filename*=UTF-8''a%20b.safetensors`.
    static func fileName(fromContentDisposition header: String?) -> String? {
        guard let header else { return nil }
        for part in header.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if part.lowercased().hasPrefix("filename*="), let encoded = part.split(separator: "'", maxSplits: 2).last {
                return String(encoded).removingPercentEncoding
            }
        }
        for part in header.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where part.lowercased().hasPrefix("filename=") {
            return String(part.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }
}

/// Turns pasted text into a model: Hugging Face and Civitai pages go to their
/// sources (so you get versions, checksums and licenses); anything else is a direct file link.
nonisolated enum ModelLink: Equatable, Sendable {
    /// `file`: set when the link points at one file (…/blob/main/x.safetensors or …/resolve/main/x.safetensors).
    case huggingFace(repoID: String, file: String?)
    case civitai(id: String)
    case direct(URL)

    static func parse(_ text: String) -> ModelLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host?.lowercased(), url.scheme != nil else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        if host == "huggingface.co" || host == "www.huggingface.co" || host == "hf.co" {
            // /owner/repo, /owner/repo/tree/main, /owner/repo/blob/main/file …; not /datasets or /spaces.
            guard parts.count >= 2, !["datasets", "spaces", "docs", "models"].contains(parts[0]) else { return nil }
            let file = parts.count > 4 && ["blob", "resolve"].contains(parts[2]) ? parts[4...].joined(separator: "/") : nil
            return .huggingFace(repoID: "\(parts[0])/\(parts[1])", file: file)
        }
        if host == "civitai.com" || host == "www.civitai.com" {
            let version = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "modelVersionId" }?.value.flatMap(Int.init)
            if parts.count >= 2, parts[0] == "models", let model = Int(parts[1]) {
                return .civitai(id: version.map { "\(model)/\($0)" } ?? String(model))
            }
            return nil
        }
        return .direct(url)
    }
}
