import Foundation

/// Civitai's public REST API (https://developer.civitai.com/docs/api/public-rest).
nonisolated enum CivitaiAPI {
    static let baseURL = URL(string: "https://civitai.com")!

    // MARK: Endpoints

    static func searchURL(for query: ModelSearchQuery) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/v1/models"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "limit", value: String(min(max(query.limit, 1), 100))),
            URLQueryItem(name: "nsfw", value: "false"),
        ]
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { items.append(URLQueryItem(name: "query", value: text)) }
        for type in types(for: query.library) { items.append(URLQueryItem(name: "types", value: type)) }
        switch query.sort {
        case .downloads: items.append(URLQueryItem(name: "sort", value: "Most Downloaded"))
        case .likes: items.append(URLQueryItem(name: "sort", value: "Highest Rated"))
        case .recent: items.append(URLQueryItem(name: "sort", value: "Newest"))
        case .trending:
            items.append(URLQueryItem(name: "sort", value: "Most Downloaded"))
            items.append(URLQueryItem(name: "period", value: "Week"))
        }
        if let task = query.task, task.mediaKind == .video {
            for base in videoBaseModels { items.append(URLQueryItem(name: "baseModels", value: base)) }
        }
        components.queryItems = items
        return components.url!
    }

    static func modelURL(id: Int) -> URL { baseURL.appendingPathComponent("api/v1/models/\(id)") }

    static func webURL(modelID: Int, versionID: Int?) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent("models/\(modelID)"), resolvingAgainstBaseURL: false)!
        if let versionID { components.queryItems = [URLQueryItem(name: "modelVersionId", value: String(versionID))] }
        return components.url!
    }

    static func downloadURL(versionID: Int) -> URL { baseURL.appendingPathComponent("api/download/models/\(versionID)") }

    /// Civitai model types ModelForge can use.
    static func types(for library: ModelSearchQuery.Library) -> [String] {
        switch library {
        case .lora: return ["LORA", "LoCon", "DoRA"]
        case .any: return ["Checkpoint", "LORA", "LoCon", "DoRA"]
        default: return ["Checkpoint"]
        }
    }

    static let videoBaseModels = [
        "LTXV", "Wan Video", "Wan Video 1.3B t2v", "Wan Video 14B t2v", "Wan Video 14B i2v 480p", "Wan Video 14B i2v 720p",
        "Wan Video 2.2 TI2V-5B", "Wan Video 2.2 I2V-A14B", "Wan Video 2.2 T2V-A14B", "Hunyuan Video", "CogVideoX",
    ]

    // MARK: Base models

    /// Family for Civitai's `baseModel` label ("SD 1.5", "SDXL 1.0", "Pony", "Flux.1 D", "Wan Video 14B t2v", …).
    static func architecture(baseModel: String?) -> ModelArchitecture {
        guard let base = baseModel?.lowercased() else { return .unknown }
        let rules: [(String, ModelArchitecture)] = [
            ("flux.2", .flux2), ("flux", .flux1),
            ("sdxl", .sdxl), ("pony", .sdxl), ("illustrious", .sdxl), ("noobai", .sdxl),
            ("sd 3", .sd3), ("sd 2", .sd2), ("sd 1", .sd15),
            ("wan video", .wan), ("ltxv", .ltxVideo), ("hunyuan video", .hunyuanVideo), ("cogvideox", .cogVideoX),
        ]
        return rules.first { base.contains($0.0) }?.1 ?? .unknown
    }

    /// A tag `ArchitectureDetector.fromNames` recognises, so detection agrees with Civitai's label.
    static func familyTag(_ architecture: ModelArchitecture) -> String? {
        switch architecture {
        case .sd15: return "sd15"
        case .sd2: return "sd2"
        case .sdxl: return "sdxl"
        case .sd3: return "sd3"
        case .flux1: return "flux"
        case .flux2: return "flux2"
        case .wan: return "wan2"
        case .ltxVideo: return "ltxv"
        case .hunyuanVideo: return "hunyuanvideo"
        case .cogVideoX: return "cogvideox"
        default: return nil
        }
    }

    // MARK: Responses

    struct Page: Decodable {
        var items: [Model]
        var metadata: Metadata?
    }

    struct Metadata: Decodable {
        var nextPage: String?
    }

    struct Model: Decodable {
        var id: Int
        var name: String
        var type: String?
        var nsfw: Bool?
        var tags: [String]?
        var creator: Creator?
        var stats: Stats?
        var modelVersions: [Version]
        var allowCommercialUse: CommercialUse?
    }

    /// `allowCommercialUse` is a list in current responses and a string in older ones.
    struct CommercialUse: Decodable {
        var values: [String]
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let list = try? container.decode([String].self) { values = list }
            else if let single = try? container.decode(String.self) { values = [single] }
            else { values = [] }
        }
    }

    struct Creator: Decodable {
        var username: String?
    }

    struct Stats: Decodable {
        var downloadCount: Int?
        var thumbsUpCount: Int?
    }

    struct Version: Decodable {
        var id: Int
        var name: String
        var baseModel: String?
        var publishedAt: Date?
        var availability: String?
        var trainedWords: [String]?
        var files: [File]?
        var images: [Image]?
    }

    struct File: Decodable {
        var id: Int?
        var name: String
        var sizeKB: Double?
        var type: String?
        var primary: Bool?
        var metadata: FileMetadata?
        var hashes: [String: String]?
        var downloadUrl: String?
    }

    struct FileMetadata: Decodable {
        var format: String?
        var size: String?
        var fp: String?
    }

    struct Image: Decodable {
        var url: String
        var nsfwLevel: Int?
        var type: String?
    }
}
