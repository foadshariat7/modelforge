import Foundation

/// A running engine the app can send work to: the local worker process, or the
/// same worker on a rented GPU (`RemoteWorkerClient`). Training and generation use
/// this so local and cloud runs share one code path.
nonisolated protocol EngineConnection: AnyObject, Sendable {
    /// Runs one request; notifications (progress) for it go to `onNotification`.
    func run(_ method: String, _ params: JSONValue, onNotification: PythonWorkerClient.NotificationHandler?) async throws -> JSONValue
    /// Cancel ("cancel"), or for training "pause"/"stop", the request in flight.
    func control(_ action: String)
}

nonisolated final class LocalEngineConnection: EngineConnection, @unchecked Sendable {
    let client: PythonWorkerClient
    private let lock = NSLock()
    private var active: Int?

    init(client: PythonWorkerClient) { self.client = client }

    func run(_ method: String, _ params: JSONValue, onNotification: PythonWorkerClient.NotificationHandler?) async throws -> JSONValue {
        lock.withLock { active = client.upcomingRequestID }
        defer { lock.withLock { active = nil } }
        return try await client.call(method, params, onNotification: onNotification)
    }

    func control(_ action: String) {
        guard let id = lock.withLock({ active }) else { return }
        let client = self.client
        Task { try? await client.call("cancel", ["request_id": .number(Double(id)), "action": .string(action)]) }
    }
}

/// Talks to `mf_remote_server.py` on a rented GPU over HTTPS with the instance's token.
///
/// - Requests stream back NDJSON (the worker's own notifications), so progress and
///   previews look exactly like a local run.
/// - If the connection drops mid-job (Wi-Fi change, sleep, proxy timeout), the job keeps
///   running on the instance; the client retries with backoff and collects the final
///   result from `/result` instead of failing or starting over.
nonisolated final class RemoteWorkerClient: EngineConnection, @unchecked Sendable {
    let baseURL: URL
    private let token: String
    private let session: URLSession
    private let lock = NSLock()
    private var active: Int?
    /// Status changes worth showing ("Connection lost, reconnecting…").
    var onStatus: (@Sendable (String) -> Void)?
    /// How long to keep trying to reach the instance after a drop.
    var reconnectWindow: TimeInterval = 30 * 60

    enum RemoteError: LocalizedError, Equatable {
        case insecureURL
        case unauthorized
        case http(Int, String?)
        case unreachable(String)

        var errorDescription: String? {
            switch self {
            case .insecureURL: return "Cloud instances are only reached over HTTPS."
            case .unauthorized: return "The cloud instance refused ModelForge\u{2019}s token."
            case .http(let status, let message): return message ?? "The cloud instance returned an error (HTTP \(status))."
            case .unreachable(let detail): return "The cloud instance can\u{2019}t be reached. \(detail)"
            }
        }
    }

    /// Only HTTPS, except to this Mac (the local test server).
    init(baseURL: URL, token: String, session: URLSession = .shared) throws {
        let local = ["127.0.0.1", "localhost", "::1"].contains(baseURL.host ?? "")
        guard baseURL.scheme == "https" || (baseURL.scheme == "http" && local) else { throw RemoteError.insecureURL }
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], timeout: TimeInterval = 60) -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func checked(_ data: Data, _ response: URLResponse) throws -> JSONValue {
        guard let http = response as? HTTPURLResponse else { throw RemoteError.unreachable("No response.") }
        if http.statusCode == 401 { throw RemoteError.unauthorized }
        let value = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        guard (200..<300).contains(http.statusCode) else {
            if let error = value["error"], let code = error["code"]?.string {
                throw WorkerError.remote(code: code, message: error["message"]?.string ?? "Error")
            }
            throw RemoteError.http(http.statusCode, nil)
        }
        return value
    }

    // MARK: Calls

    func health() async throws -> JSONValue {
        let (data, response) = try await session.data(for: request("health", timeout: 15))
        return try checked(data, response)
    }

    func run(_ method: String, _ params: JSONValue, onNotification: PythonWorkerClient.NotificationHandler?) async throws -> JSONValue {
        var request = request("rpc", method: "POST", timeout: 120) // keepalives arrive every 15 s
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(["method": .string(method), "params": params]))
        lock.withLock { active = nil }
        defer { lock.withLock { active = nil } }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                if http.statusCode == 401 { throw RemoteError.unauthorized }
                throw RemoteError.http(http.statusCode, nil)
            }
            for try await line in bytes.lines {
                guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { continue }
                if let id = message["request_id"]?.int, message["method"] == nil {
                    lock.withLock { active = id }
                } else if let method = message["method"]?.string {
                    onNotification?(method, message["params"] ?? .null)
                } else if let final = try finalResult(message) {
                    return final
                }
            }
            throw URLError(.networkConnectionLost)
        } catch let error as URLError where Self.isTransient(error) {
            guard let id = lock.withLock({ active }) else { throw RemoteError.unreachable(error.localizedDescription) }
            return try await reattach(id)
        }
    }

    /// The final message: its result, or the worker's error. nil for anything else.
    private func finalResult(_ message: JSONValue) throws -> JSONValue? {
        if let error = message["error"] {
            throw WorkerError.remote(code: error["code"]?.string ?? "error", message: error["message"]?.string ?? "Error")
        }
        return message["result"]
    }

    static func isTransient(_ error: URLError) -> Bool {
        [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
         .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed, .internationalRoamingOff].contains(error.code)
    }

    /// After a drop: keep asking the instance for the request's result until it finishes.
    private func reattach(_ id: Int) async throws -> JSONValue {
        onStatus?("Connection lost. Reconnecting; the job keeps running in the cloud\u{2026}")
        let deadline = Date().addingTimeInterval(reconnectWindow)
        var delay: Double = 2
        while Date() < deadline {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request("result", query: [URLQueryItem(name: "request_id", value: String(id))], timeout: 70))
                let value = try checked(data, response)
                if value["pending"] == .bool(true) {
                    onStatus?("Reconnected. Waiting for the job to finish\u{2026}")
                    delay = 2
                    continue
                }
                onStatus?("Reconnected.")
                if let final = try finalResult(value) { return final }
                return value
            } catch let error as URLError where Self.isTransient(error) {
                try await Task.sleep(for: .seconds(delay))
                delay = min(30, delay * 2)
            }
        }
        throw RemoteError.unreachable("It stopped responding for \(Int(reconnectWindow / 60)) minutes.")
    }

    func control(_ action: String) {
        guard let id = lock.withLock({ active }) else { return }
        var request = request("cancel", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(JSONValue.object(["request_id": .number(Double(id)), "action": .string(action)]))
        let session = self.session
        Task { _ = try? await session.data(for: request) }
    }

    // MARK: Files and models

    /// Uploads a file into the instance's workspace (`inputs/<relativePath>`); returns its path there.
    func upload(_ file: URL, as relativePath: String) async throws -> String {
        let encoded = relativePath.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        var request = URLRequest(url: URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/files/" + encoded)!, timeoutInterval: 600)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.upload(for: request, fromFile: file)
        guard let path = try checked(data, response)["path"]?.string else { throw RemoteError.http(500, "The upload wasn\u{2019}t stored.") }
        return path
    }

    /// Downloads a file from the instance's workspace.
    func download(_ remotePath: String, to destination: URL) async throws {
        let (temporary, response) = try await session.download(for: request("files", query: [URLQueryItem(name: "path", value: remotePath)], timeout: 600))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temporary)
            throw RemoteError.http((response as? HTTPURLResponse)?.statusCode ?? 0, "A result file couldn\u{2019}t be downloaded from the instance.")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Has the instance download a Hugging Face model (only the listed files); returns its folder there.
    func downloadModel(repo: String, revision: String?, files: [String]) async throws -> String {
        var request = request("models", method: "POST", timeout: 3600)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: JSONValue] = ["repo": .string(repo), "allow_patterns": .array(files.map { .string($0) })]
        if let revision { body["revision"] = .string(revision) }
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        let (data, response) = try await session.data(for: request)
        guard let path = try checked(data, response)["path"]?.string else { throw RemoteError.http(500, "The instance didn\u{2019}t report where it saved the model.") }
        return path
    }
}
