import Foundation

/// A submitted hosted request: what's needed to poll, fetch and cancel it.
nonisolated struct HostedHandle: Codable, Equatable, Sendable {
    var id: String
    var statusURL: URL?
    var resultURL: URL?
    var cancelURL: URL?
}

nonisolated enum HostedStatus: Equatable, Sendable {
    case queued(position: Int?)
    case running
    case succeeded(outputs: [URL], seed: UInt32?)
    case failed(String)
    case cancelled
}

nonisolated enum CloudError: LocalizedError, Equatable {
    case noKey(CloudProviderKind)
    case unauthorized(CloudProviderKind)
    case insufficientFunds(CloudProviderKind)
    case rejected(String)
    case unavailable(String)
    case network(String)
    case limitReached(String)
    /// A response pointed somewhere the API key mustn't go.
    case untrustedURL(CloudProviderKind, String)

    var errorDescription: String? {
        switch self {
        case .noKey(let provider): return "Add your \(provider.title) API key in Settings \u{2192} Cloud first."
        case .unauthorized(let provider): return "\(provider.title) didn\u{2019}t accept your API key. Check it in Settings \u{2192} Cloud."
        case .insufficientFunds(let provider): return "Your \(provider.title) account doesn\u{2019}t have enough credit. Add credit on \(provider.title)\u{2019}s website and try again."
        case .rejected(let message): return message
        case .unavailable(let message): return message
        case .network(let message): return message
        case .limitReached(let message): return message
        case .untrustedURL(let provider, let host):
            return "\(provider.title) returned an address outside \(provider.title) (\(host)), so ModelForge didn\u{2019}t send your API key there. Try again; if it keeps happening, check the job on \(provider.title)\u{2019}s website."
        }
    }
}

/// A pay-per-generation API (fal, Replicate).
nonisolated protocol HostedProvider: Sendable {
    var kind: CloudProviderKind { get }
    func submit(_ model: HostedModel, input: [String: JSONValue]) async throws -> HostedHandle
    func status(_ handle: HostedHandle, model: HostedModel) async throws -> HostedStatus
    func cancel(_ handle: HostedHandle, model: HostedModel) async throws
    /// Live prices for models, when the provider publishes them (nil entries: unknown).
    func prices(for models: [HostedModel]) async throws -> [String: HostedPrice]
    /// Checks a key; returns a short description (account or "OK").
    func validate(key: String) async throws -> String
}

nonisolated extension HostedProvider {
    static func check(_ response: HTTPURLResponse, _ data: Data, provider: CloudProviderKind) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401, 403: throw CloudError.unauthorized(provider)
        case 402: throw CloudError.insufficientFunds(provider)
        case 404: throw CloudError.rejected("\(provider.title) doesn\u{2019}t know this model or request (it may have been renamed).")
        case 422, 400:
            throw CloudError.rejected("\(provider.title) rejected the request: \(detail(data) ?? "invalid input").")
        case 429: throw CloudError.unavailable("\(provider.title) is limiting requests right now. Wait a minute and try again.")
        default: throw CloudError.unavailable("\(provider.title) returned an error (HTTP \(response.statusCode))\(detail(data).map { ": \($0)" } ?? ".")")
        }
    }

    /// The most useful message in an error body (fal: detail; Replicate: detail/title).
    static func detail(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let text = object["detail"] as? String { return String(text.prefix(300)) }
        if let list = object["detail"] as? [[String: Any]] {
            return list.compactMap { item -> String? in
                guard let message = item["msg"] as? String else { return nil }
                let field = (item["loc"] as? [Any])?.last.map { "\($0)" }
                return field.map { "\($0): \(message)" } ?? message
            }.joined(separator: "; ")
        }
        if let text = object["error"] as? String { return String(text.prefix(300)) }
        return object["title"] as? String
    }
}

// MARK: - fal.ai

/// fal's queue API: submit → poll status → fetch result; cancel. Prices from its Platform API.
nonisolated struct FalProvider: HostedProvider {
    let kind: CloudProviderKind = .fal
    let http: HTTPClient
    let key: String

    static let queueBase = URL(string: "https://queue.fal.run")!
    static let apiBase = URL(string: "https://api.fal.ai/v1")!

    private func request(_ url: URL, method: String = "GET", body: [String: JSONValue]? = nil) throws -> URLRequest {
        // Status, result and cancel URLs come from fal's responses: the key only goes to fal's own hosts.
        guard CredentialScope.fal.allows(url) else { throw CloudError.untrustedURL(.fal, url.host ?? url.absoluteString) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        }
        return request
    }

    func submit(_ model: HostedModel, input: [String: JSONValue]) async throws -> HostedHandle {
        let (data, response) = try await http.send(try request(Self.queueBase.appendingPathComponent(model.id), method: "POST", body: input), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        let object = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let id = object["request_id"]?.string else { throw CloudError.unavailable("fal didn\u{2019}t return a request id.") }
        // Use the URLs fal returns (they don't always match the model path).
        return HostedHandle(id: id, statusURL: object["status_url"]?.string.flatMap(URL.init(string:)),
                            resultURL: object["response_url"]?.string.flatMap(URL.init(string:)),
                            cancelURL: object["cancel_url"]?.string.flatMap(URL.init(string:)))
    }

    func status(_ handle: HostedHandle, model: HostedModel) async throws -> HostedStatus {
        guard let statusURL = handle.statusURL, let resultURL = handle.resultURL else { throw CloudError.unavailable("Missing fal request URLs.") }
        let (data, response) = try await http.send(try request(statusURL), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        let object = try JSONDecoder().decode(JSONValue.self, from: data)
        switch object["status"]?.string {
        case "IN_QUEUE": return .queued(position: object["queue_position"]?.int)
        case "IN_PROGRESS": return .running
        case "COMPLETED":
            // Failed and cancelled requests are also COMPLETED; the result says which.
            let (resultData, resultResponse) = try await http.send(try request(resultURL), maxBytes: 8 << 20)
            if resultResponse.statusCode >= 400 {
                return .failed(Self.detail(resultData) ?? "fal reported an error (HTTP \(resultResponse.statusCode)).")
            }
            let result = try JSONDecoder().decode(JSONValue.self, from: resultData)
            let urls = HostedCatalog.outputURLs(result)
            guard !urls.isEmpty else { return .failed(Self.detail(resultData) ?? "fal returned no output.") }
            return .succeeded(outputs: urls, seed: result["seed"]?.int.map { UInt32(truncatingIfNeeded: $0) })
        default:
            return .running
        }
    }

    func cancel(_ handle: HostedHandle, model: HostedModel) async throws {
        guard let url = handle.cancelURL else { return }
        _ = try? await http.send(try request(url, method: "PUT"), maxBytes: 1 << 16)
    }

    func prices(for models: [HostedModel]) async throws -> [String: HostedPrice] {
        let ids = models.filter { $0.provider == .fal }.map(\.id)
        guard !ids.isEmpty else { return [:] }
        var components = URLComponents(url: Self.apiBase.appendingPathComponent("models/pricing"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "endpoint_id", value: ids.joined(separator: ","))]
        let (data, response) = try await http.send(try request(components.url!), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        return Self.parsePrices(data)
    }

    static func parsePrices(_ data: Data) -> [String: HostedPrice] {
        guard let object = try? JSONDecoder().decode(JSONValue.self, from: data), let list = object["prices"]?.array else { return [:] }
        var prices: [String: HostedPrice] = [:]
        for entry in list {
            guard let id = entry["endpoint_id"]?.string, let amount = entry["unit_price"]?.double,
                  (entry["currency"]?.string ?? "USD").uppercased() == "USD",
                  let price = HostedPrice(amount: amount, falUnit: entry["unit"]?.string ?? "") else { continue }
            prices[id] = price
        }
        return prices
    }

    func validate(key: String) async throws -> String {
        let probe = FalProvider(http: http, key: key)
        var components = URLComponents(url: Self.apiBase.appendingPathComponent("models/pricing"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "endpoint_id", value: "fal-ai/flux/schnell")]
        let (data, response) = try await http.send(try probe.request(components.url!), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        return "Key accepted"
    }
}

// MARK: - Replicate

/// Replicate's predictions API for official models (`/v1/models/{owner}/{name}/predictions`).
nonisolated struct ReplicateProvider: HostedProvider {
    let kind: CloudProviderKind = .replicate
    let http: HTTPClient
    let key: String

    static let base = URL(string: "https://api.replicate.com/v1")!

    private func request(_ url: URL, method: String = "GET", body: [String: JSONValue]? = nil) throws -> URLRequest {
        // Polling and cancel URLs come from Replicate's responses: the key only goes to api.replicate.com.
        guard CredentialScope.replicate.allows(url) else { throw CloudError.untrustedURL(.replicate, url.host ?? url.absoluteString) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        }
        return request
    }

    func submit(_ model: HostedModel, input: [String: JSONValue]) async throws -> HostedHandle {
        let url = Self.base.appendingPathComponent("models/\(model.id)/predictions")
        let (data, response) = try await http.send(try request(url, method: "POST", body: ["input": .object(input)]), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        let object = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let id = object["id"]?.string else { throw CloudError.unavailable("Replicate didn\u{2019}t return a prediction id.") }
        return HostedHandle(id: id, statusURL: object["urls"]?["get"]?.string.flatMap(URL.init(string:)) ?? Self.base.appendingPathComponent("predictions/\(id)"),
                            resultURL: nil,
                            cancelURL: object["urls"]?["cancel"]?.string.flatMap(URL.init(string:)) ?? Self.base.appendingPathComponent("predictions/\(id)/cancel"))
    }

    func status(_ handle: HostedHandle, model: HostedModel) async throws -> HostedStatus {
        let url = handle.statusURL ?? Self.base.appendingPathComponent("predictions/\(handle.id)")
        let (data, response) = try await http.send(try request(url), maxBytes: 4 << 20)
        try Self.check(response, data, provider: kind)
        let object = try JSONDecoder().decode(JSONValue.self, from: data)
        switch object["status"]?.string {
        case "starting": return .queued(position: nil)
        case "processing": return .running
        case "succeeded":
            let urls = HostedCatalog.outputURLs(object["output"] ?? .null)
            return urls.isEmpty ? .failed("Replicate returned no output.") : .succeeded(outputs: urls, seed: nil)
        case "failed": return .failed(object["error"]?.string ?? "The prediction failed.")
        case "canceled": return .cancelled
        default: return .running
        }
    }

    func cancel(_ handle: HostedHandle, model: HostedModel) async throws {
        let url = handle.cancelURL ?? Self.base.appendingPathComponent("predictions/\(handle.id)/cancel")
        _ = try? await http.send(try request(url, method: "POST"), maxBytes: 1 << 16)
    }

    /// Replicate has no pricing API; official models use the bundled per-output table.
    func prices(for models: [HostedModel]) async throws -> [String: HostedPrice] { [:] }

    func validate(key: String) async throws -> String {
        let probe = ReplicateProvider(http: http, key: key)
        let (data, response) = try await http.send(try probe.request(Self.base.appendingPathComponent("account")), maxBytes: 1 << 20)
        try Self.check(response, data, provider: kind)
        let object = try? JSONDecoder().decode(JSONValue.self, from: data)
        return object?["username"]?.string.map { "Signed in as \($0)" } ?? "Key accepted"
    }
}
