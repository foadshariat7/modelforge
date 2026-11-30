import Foundation

/// Wire types and URL construction for the Hugging Face Hub REST API.
/// Only fields ModelForge uses are decoded; everything is optional because
/// the API omits fields freely.
nonisolated enum HuggingFaceAPI {
    static let baseURL = URL(string: "https://huggingface.co")!

    /// Fields requested for search results (otherwise `gated` and `lastModified` are missing).
    static let searchExpansions = ["gated", "downloads", "likes", "pipeline_tag", "library_name", "tags", "lastModified"]

    static func searchURL(for query: ModelSearchQuery) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/models"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = []
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { items.append(URLQueryItem(name: "search", value: text)) }
        if let task = query.task { items.append(URLQueryItem(name: "pipeline_tag", value: task.rawValue)) }
        switch query.library {
        case .any: break
        case .lora: items.append(URLQueryItem(name: "filter", value: "lora")) // a tag, not a library
        default: items.append(URLQueryItem(name: "library", value: query.library.rawValue))
        }
        let sortKey: String
        switch query.sort {
        case .downloads: sortKey = "downloads"
        case .likes: sortKey = "likes"
        case .trending: sortKey = "trendingScore"
        case .recent: sortKey = "lastModified"
        }
        items.append(URLQueryItem(name: "sort", value: sortKey))
        items.append(URLQueryItem(name: "direction", value: "-1"))
        items.append(URLQueryItem(name: "limit", value: String(query.limit)))
        for field in searchExpansions { items.append(URLQueryItem(name: "expand[]", value: field)) }
        components.queryItems = items
        return components.url!
    }

    /// `blobs=true` adds file sizes and LFS SHA-256s to `siblings`.
    static func modelInfoURL(repoID: String) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/models/\(repoID)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "blobs", value: "true")]
        return components.url!
    }

    static func resolveURL(repoID: String, revision: String, path: String) -> URL {
        let encodedPath = path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        return URL(string: "\(baseURL.absoluteString)/\(repoID)/resolve/\(revision)/\(encodedPath)")!
    }

    static func webURL(repoID: String) -> URL { baseURL.appendingPathComponent(repoID) }

    static let whoAmIURL = baseURL.appendingPathComponent("api/whoami-v2")

    /// Parses `Link: <https://…cursor=…>; rel="next"`.
    static func nextPageURL(fromLinkHeader header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let segments = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard segments.count >= 2, segments.dropFirst().contains(where: { $0 == "rel=\"next\"" }) else { continue }
            let urlPart = segments[0].trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return URL(string: urlPart)
        }
        return nil
    }

    // MARK: - DTOs

    /// `gated` is `false`, `"auto"` or `"manual"`.
    struct Gated: Decodable, Equatable {
        var status: GatedStatus

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let flag = try? container.decode(Bool.self) {
                status = flag ? .automatic : .open
            } else if let text = try? container.decode(String.self) {
                status = text == "manual" ? .manual : .automatic
            } else {
                status = .open
            }
        }
    }

    /// A string or array of strings (cardData.license can be either).
    struct StringOrArray: Decodable, Equatable {
        var value: String?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { value = text }
            else if let list = try? container.decode([String].self) { value = list.first }
            else { value = nil }
        }
    }

    struct ModelSummary: Decodable {
        var id: String
        var likes: Int?
        var downloads: Int?
        var tags: [String]?
        var pipeline_tag: String?
        var library_name: String?
        var lastModified: Date?
        var gated: Gated?
    }

    struct Sibling: Decodable {
        struct LFS: Decodable {
            var sha256: String?
            var size: UInt64?
        }
        var rfilename: String
        var size: UInt64?
        var lfs: LFS?
    }

    struct CardData: Decodable {
        var license: StringOrArray?
        var license_link: String?
        var license_name: String?
    }

    struct Config: Decodable {
        struct Diffusers: Decodable { var _class_name: String? }
        var diffusers: Diffusers?
    }

    struct ModelInfo: Decodable {
        var id: String
        var sha: String?
        var likes: Int?
        var downloads: Int?
        var tags: [String]?
        var pipeline_tag: String?
        var library_name: String?
        var lastModified: Date?
        var gated: Gated?
        var cardData: CardData?
        var config: Config?
        var siblings: [Sibling]?
    }

    struct WhoAmI: Decodable {
        var name: String
    }
}
