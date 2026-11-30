import Foundation

/// Errors shared by all model sources, phrased so the UI can show them directly.
nonisolated enum ModelSourceError: LocalizedError, Equatable, Sendable {
    /// 401/403: gated repo without access, or a bad token.
    case unauthorized
    case notFound
    case rateLimited
    case http(Int)
    case invalidResponse(String)
    case offline
    case notImplemented(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "You don\u{2019}t have access to this model. If it\u{2019}s gated or needs an account, accept its license on the source\u{2019}s website and add your Hugging Face token or Civitai API key in Settings."
        case .notFound:
            return "The model or file wasn\u{2019}t found. It may have been renamed or removed."
        case .rateLimited:
            return "The server is limiting requests right now. Wait a minute and try again, or add an access token in Settings for higher limits."
        case .http(let status):
            return "The server returned an error (HTTP \(status)). Try again later."
        case .invalidResponse(let detail):
            return "Received an unexpected response: \(detail)"
        case .offline:
            return "You appear to be offline. Check your internet connection."
        case .notImplemented(let detail):
            return detail
        }
    }

    static func from(status: Int) -> ModelSourceError? {
        switch status {
        case 200..<300: return nil
        case 401, 403: return .unauthorized
        case 404: return .notFound
        case 429: return .rateLimited
        default: return .http(status)
        }
    }
}

/// Minimal HTTP abstraction so sources and the header reader can be unit-tested
/// with canned responses.
nonisolated protocol HTTPClient: Sendable {
    /// Performs the request. When `maxBytes` is set, stops reading the body after
    /// that many bytes and cancels the transfer, which protects against servers
    /// that ignore `Range` and start sending a whole multi-gigabyte file.
    func send(_ request: URLRequest, maxBytes: Int?) async throws -> (Data, HTTPURLResponse)
}

nonisolated struct URLSessionHTTPClient: HTTPClient {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(_ request: URLRequest, maxBytes: Int?) async throws -> (Data, HTTPURLResponse) {
        do {
            guard let maxBytes else {
                let (data, response) = try await session.data(for: request, delegate: ResponseSizeGuard(maxBytes: nil))
                guard let http = response as? HTTPURLResponse else { throw ModelSourceError.invalidResponse("not HTTP") }
                return (data, http)
            }
            // Streamed and counted, so the limit holds whatever the headers claim (or omit).
            let (bytes, response) = try await session.bytes(for: request, delegate: ResponseSizeGuard(maxBytes: maxBytes))
            guard let http = response as? HTTPURLResponse else { throw ModelSourceError.invalidResponse("not HTTP") }
            let success = (200..<300).contains(http.statusCode)
            if success, http.expectedContentLength > Int64(maxBytes) {
                bytes.task.cancel()
                throw Self.tooMuch
            }
            let range = success && http.statusCode == 206 ? try ByteRangeCheck(request: request, response: http, maxBytes: maxBytes) : nil
            var data = Data()
            data.reserveCapacity(min(maxBytes, http.expectedContentLength > 0 ? Int(http.expectedContentLength) : 64 * 1024))
            for try await byte in bytes {
                guard data.count < maxBytes else {
                    bytes.task.cancel()
                    // Error bodies are only read for their message: keep what fits.
                    if success { throw Self.tooMuch }
                    break
                }
                data.append(byte)
            }
            try range?.validate(bodyLength: data.count)
            return (data, http)
        } catch let error as URLError where error.code == .cancelled {
            throw ModelSourceError.invalidResponse("the server sent more data than requested (it may not support range requests)")
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .timedOut].contains(error.code) {
            throw ModelSourceError.offline
        }
    }
}

extension URLSessionHTTPClient {
    nonisolated static let tooMuch = ModelSourceError.invalidResponse("the server sent more data than requested (it may not support range requests)")
}

/// A 206 response must be the range that was asked for: `Content-Range: bytes
/// <start>-<end>/<total>` starting where the request's `Range` starts, ending no later
/// than it ends, consistent with the total, and the body exactly that long.
nonisolated struct ByteRangeCheck: Sendable {
    let start: Int64
    let end: Int64

    init(request: URLRequest, response: HTTPURLResponse, maxBytes: Int) throws {
        let mismatch = ModelSourceError.invalidResponse("the server returned a different part of the file than requested")
        guard let asked = request.value(forHTTPHeaderField: "Range"), let requested = Self.parseRequest(asked) else { throw mismatch }
        guard let header = response.value(forHTTPHeaderField: "Content-Range"), let got = Self.parseContentRange(header) else { throw mismatch }
        guard got.start <= got.end, got.total.map({ got.end < $0 }) ?? true else { throw mismatch }
        if let wanted = requested.start, got.start != wanted { throw mismatch }
        if let last = requested.end, got.end > last { throw mismatch }
        if requested.start == nil, let suffix = requested.end, got.end - got.start + 1 > suffix { throw mismatch } // bytes=-N
        guard got.end - got.start + 1 <= Int64(maxBytes) else { throw URLSessionHTTPClient.tooMuch }
        start = got.start
        end = got.end
    }

    func validate(bodyLength: Int) throws {
        guard Int64(bodyLength) == end - start + 1 else {
            throw ModelSourceError.invalidResponse("the server sent \(bodyLength) bytes for a \(end - start + 1)-byte range")
        }
    }

    /// `bytes=a-b`, `bytes=a-` or `bytes=-n` (single ranges only). For a suffix range, `end` is n.
    static func parseRequest(_ value: String) -> (start: Int64?, end: Int64?)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes="), !trimmed.contains(",") else { return nil }
        let parts = trimmed.dropFirst("bytes=".count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let start = parts[0].isEmpty ? nil : Int64(parts[0].trimmingCharacters(in: .whitespaces))
        let end = parts[1].isEmpty ? nil : Int64(parts[1].trimmingCharacters(in: .whitespaces))
        if !parts[0].isEmpty && start == nil { return nil }
        if !parts[1].isEmpty && end == nil { return nil }
        if start == nil && end == nil { return nil }
        return (start, end)
    }

    /// `bytes <start>-<end>/<total or *>`.
    static func parseContentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64?)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst("bytes ".count).split(separator: "/", maxSplits: 1)
        guard spec.count == 2 else { return nil }
        let bounds = spec[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return nil }
        let total: Int64?
        if spec[1] == "*" { total = nil } else if let value = Int64(spec[1]) { total = value } else { return nil }
        return (start, end, total)
    }
}

/// Cancels a transfer as soon as the response headers show it would exceed
/// the expected size, e.g. a server ignoring `Range` and starting to send a
/// 20 GB file. Checked before any body bytes arrive; the byte count itself is
/// enforced while streaming (`URLSessionHTTPClient.send`).
/// Also applies `RedirectPolicy` to every redirect.
nonisolated final class ResponseSizeGuard: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let maxBytes: Int?

    init(maxBytes: Int?) {
        self.maxBytes = maxBytes
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(RedirectPolicy.follow(request, from: task.originalRequest))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let maxBytes else { return completionHandler(.allow) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let length = response.expectedContentLength
        // Error bodies are small; let them through so status mapping works. An unknown
        // length is allowed: `URLSessionHTTPClient.send` counts the bytes as they stream.
        let tooLarge = (200..<300).contains(status) && length > Int64(maxBytes)
        completionHandler(tooLarge ? .cancel : .allow)
    }
}

/// What credentials may follow a redirect. Sources send tokens only to their
/// own host; download links redirect to CDNs with pre-signed URLs that need none.
nonisolated enum RedirectPolicy {
    /// The request to follow, or nil to stop: HTTPS → HTTP downgrades are refused,
    /// and `Authorization` is removed whenever the host changes.
    static func follow(_ request: URLRequest, from original: URLRequest?) -> URLRequest? {
        if original?.url?.scheme?.lowercased() == "https", request.url?.scheme?.lowercased() != "https" { return nil }
        guard let originalHost = original?.url?.host?.lowercased(), originalHost != request.url?.host?.lowercased() else { return request }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        return copy
    }
}

/// Which destinations may receive a credential. A key is attached only to an `https`
/// URL on the default port whose host is on that service's allowlist, so a URL taken
/// from a response (a provider's status or result link, a file listing's download
/// link) can never carry the key somewhere else.
nonisolated enum CredentialScope: Sendable, CaseIterable {
    case fal, replicate, runpod, huggingFace, civitai

    /// Exact hosts.
    var hosts: Set<String> {
        switch self {
        case .fal: return ["queue.fal.run", "fal.run", "api.fal.ai", "rest.alpha.fal.ai"]
        case .replicate: return ["api.replicate.com"]
        case .runpod: return ["api.runpod.io", "rest.runpod.io"]
        case .huggingFace: return ["huggingface.co", "hf.co"]
        case .civitai: return ["civitai.com"]
        }
    }

    /// Hosts whose subdomains also belong to the service.
    var parentDomains: [String] {
        switch self {
        case .huggingFace: return ["huggingface.co"]
        default: return []
        }
    }

    init?(source: ModelSourceKind) {
        switch source {
        case .huggingFace: self = .huggingFace
        case .civitai: self = .civitai
        case .url, .local: return nil
        }
    }

    func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, var host = url.host?.lowercased() else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        return hosts.contains(host) || parentDomains.contains { host.hasSuffix("." + $0) }
    }

    /// `headers` when `url` is allowed, else `headers` without credentials.
    func headers(_ headers: [String: String], for url: URL) -> [String: String] {
        allows(url) ? headers : headers.filter { !Self.credentialHeaders.contains($0.key.lowercased()) }
    }

    static let credentialHeaders: Set<String> = ["authorization", "cookie", "x-api-key"]
}

extension HTTPClient {
    /// GET + JSON decode with status mapping.
    nonisolated func getJSON<T: Decodable>(_ type: T.Type, from request: URLRequest, decoder: JSONDecoder = .huggingFace) async throws -> (T, HTTPURLResponse) {
        let (data, response) = try await send(request, maxBytes: nil)
        if let error = ModelSourceError.from(status: response.statusCode) { throw error }
        do {
            return (try decoder.decode(T.self, from: data), response)
        } catch {
            throw ModelSourceError.invalidResponse("couldn\u{2019}t read \(T.self): \(error.localizedDescription)")
        }
    }
}

extension JSONDecoder {
    nonisolated static var huggingFace: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Bad date \(string)")
        }
        return decoder
    }
}
