import Foundation

/// RunPod REST API v2 (`https://api.runpod.io/v2/…`, Bearer key). v1 was retired on
/// November 15, 2026. Pods ModelForge starts are named `modelforge-…` so leftovers can
/// be found and terminated.
nonisolated struct RunPodAPI: Sendable {
    static let base = URL(string: "https://api.runpod.io")!
    static let namePrefix = "modelforge-"
    static let workerPort = 8000
    /// The pods page of RunPod's console, for stopping an instance by hand.
    static let consoleURL = URL(string: "https://console.runpod.io/pods")!

    let http: HTTPClient
    let key: String

    struct Pod: Equatable, Sendable {
        var id: String
        var name: String
        /// PROVISIONING, STARTING, RUNNING, EXITED, ERROR, TERMINATED.
        var status: String
        /// USD per hour while running.
        var costPerHour: Double
        var gpuID: String?
        var createdAt: Date?

        var isModelForge: Bool { name.hasPrefix(RunPodAPI.namePrefix) }
        var isBilling: Bool { ["PROVISIONING", "STARTING", "RUNNING"].contains(status) }
    }

    /// GPU types ModelForge offers, cheapest first within each memory size. Prices are
    /// fallbacks (USD/h, checked November 2026); live prices replace them when a key is set.
    static let knownGPUs: [CloudGPU] = [
        CloudGPU(id: "NVIDIA GeForce RTX 4090", name: "RTX 4090", memoryGB: 24, securePerHour: 0.44, communityPerHour: 0.31, speed: 1.0),
        CloudGPU(id: "NVIDIA RTX A6000", name: "RTX A6000", memoryGB: 48, securePerHour: 0.49, communityPerHour: 0.33, speed: 0.6),
        CloudGPU(id: "NVIDIA L40S", name: "L40S", memoryGB: 48, securePerHour: 0.86, communityPerHour: 0.79, speed: 1.0),
        CloudGPU(id: "NVIDIA A100 80GB PCIe", name: "A100 80 GB", memoryGB: 80, securePerHour: 1.64, communityPerHour: 1.19, speed: 1.1),
        CloudGPU(id: "NVIDIA H100 80GB HBM3", name: "H100 80 GB", memoryGB: 80, securePerHour: 2.99, communityPerHour: 2.69, speed: 2.0),
    ]

    /// The public HTTPS address of a pod's HTTP port, through RunPod's proxy.
    static func proxyURL(podID: String, port: Int = workerPort) -> URL {
        URL(string: "https://\(podID)-\(port).proxy.runpod.net")!
    }

    private func request(_ path: String, method: String = "GET", body: JSONValue? = nil, query: [URLQueryItem] = []) throws -> URLRequest {
        var components = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url, CredentialScope.runpod.allows(url) else { throw CloudError.untrustedURL(.runpod, components.host ?? "") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (JSONValue, Int) {
        let (data, response) = try await http.send(request, maxBytes: 4 << 20)
        let value = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        switch response.statusCode {
        case 200..<300: return (value, response.statusCode)
        case 401, 403: throw CloudError.unauthorized(.runpod)
        case 402: throw CloudError.insufficientFunds(.runpod)
        case 404: return (value, 404)
        case 429: throw CloudError.unavailable("RunPod is limiting requests right now. Wait a minute and try again.")
        default:
            // RFC 9457: title, detail, errors[].
            let detail = value["detail"]?.string ?? value["title"]?.string
            let errors = value["errors"]?.array?.compactMap { $0.string }.joined(separator: "; ")
            throw CloudError.rejected("RunPod: \([detail, errors].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")) (HTTP \(response.statusCode))")
        }
    }

    static func parsePod(_ value: JSONValue) -> Pod? {
        guard let id = value["id"]?.string else { return nil }
        return Pod(id: id, name: value["name"]?.string ?? "", status: value["status"]?.string ?? "UNKNOWN",
                   costPerHour: value["cost"]?.double ?? 0, gpuID: value["gpu"]?["id"]?.string,
                   createdAt: value["createdAt"]?.string.flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    // MARK: Pods

    /// Starts a pod running the remote worker image. Billing starts now.
    func createPod(name: String, image: String, gpuID: String, env: [String: String], secure: Bool, diskGB: Int = 80) async throws -> Pod {
        let body: JSONValue = [
            "name": .string(name),
            "image": .string(image),
            "gpu": ["id": .string(gpuID), "count": 1],
            "disk": .number(Double(diskGB)),
            "env": .object(env.mapValues { .string($0) }),
            "ports": [.string("\(Self.workerPort)/http")],
            "cloud": .string(secure ? "SECURE" : "COMMUNITY"),
        ]
        let (value, status) = try await send(try request("v2/pods", method: "POST", body: body))
        guard status != 404, let pod = Self.parsePod(value) else { throw CloudError.unavailable("RunPod didn\u{2019}t return the new pod.") }
        return pod
    }

    func pod(id: String) async throws -> Pod? {
        let (value, status) = try await send(try request("v2/pods/\(id)"))
        return status == 404 ? nil : Self.parsePod(value)
    }

    /// All pods on the account (follows pagination).
    func listPods() async throws -> [Pod] {
        var pods: [Pod] = []
        var cursor: String?
        repeat {
            var query = [URLQueryItem(name: "limit", value: "1000")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let (value, _) = try await send(try request("v2/pods", query: query))
            pods += (value["pods"]?.array ?? []).compactMap(Self.parsePod)
            cursor = value["pagination"]?["hasNextPage"] == .bool(true) ? value["pagination"]?["nextCursor"]?.string : nil
        } while cursor != nil
        return pods
    }

    /// Terminates a pod (stops billing and deletes its disk). A pod that's already gone is fine.
    func terminate(id: String) async throws {
        _ = try await send(try request("v2/pods/\(id)/action", method: "POST", body: ["action": "terminate"]))
    }

    // MARK: Catalog

    /// Live price and memory for a GPU type.
    func gpuType(_ gpu: CloudGPU) async throws -> CloudGPU {
        let encoded = gpu.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? gpu.id
        var request = try request("v2/catalog/gpus")
        request.url = URL(string: Self.base.absoluteString + "/v2/catalog/gpus/" + encoded)
        let (value, status) = try await send(request)
        guard status != 404 else { return gpu }
        var updated = gpu
        if let memory = value["memory"]?.int { updated.memoryGB = memory }
        if let secure = value["price"]?["secure"]?.double { updated.securePerHour = secure }
        if let community = value["price"]?["community"]?.double { updated.communityPerHour = community }
        if value["secure"] == .bool(false) { updated.securePerHour = nil }
        if value["community"] == .bool(false) { updated.communityPerHour = nil }
        return updated
    }

    func validate() async throws -> String {
        _ = try await send(try request("v2/pods", query: [URLQueryItem(name: "limit", value: "1")]))
        return "Key accepted"
    }
}
