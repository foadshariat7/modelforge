import CryptoKit
import Foundation

/// Publishes a trained LoRA to the user's own Hugging Face account with the
/// user's own token (from the Keychain). Only ever started from the Upload
/// sheet, which says what will be uploaded and where.
///
/// Uses the Hub's HTTP commit API, the same one `huggingface_hub` uses:
/// 1. `POST /api/repos/create` (an existing repo of the user's is fine),
/// 2. `POST /api/models/<repo>/preupload/main` asks whether each file goes to LFS,
/// 3. LFS files: `POST <repo>.git/info/lfs/objects/batch`, then `PUT` the bytes to
///    the returned URL (skipped when the Hub already has them) and verify,
/// 4. `POST /api/models/<repo>/commit/main` with an NDJSON body listing the files.
nonisolated struct HuggingFaceUploader: Sendable {
    struct FileToUpload: Sendable {
        var pathInRepo: String
        var source: URL
    }

    enum UploadError: LocalizedError, Equatable {
        case noToken
        case invalidName
        case server(String)

        var errorDescription: String? {
            switch self {
            case .noToken: return "Add a Hugging Face token with write access in Settings \u{2192} Hugging Face first."
            case .invalidName: return "Use letters, numbers, hyphens, underscores and dots for the name (up to 96 characters)."
            case .server(let message): return message
            }
        }
    }

    /// PUTs a file's bytes (streamed from disk) to a pre-signed URL.
    typealias PutFile = @Sendable (URLRequest, URL) async throws -> HTTPURLResponse

    let http: HTTPClient
    let token: String
    let putFile: PutFile

    init(http: HTTPClient = URLSessionHTTPClient(), token: String, putFile: PutFile? = nil) {
        self.http = http
        self.token = token
        self.putFile = putFile ?? { request, file in
            let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            guard let http = response as? HTTPURLResponse else { throw UploadError.server("No response from the upload server.") }
            return http
        }
    }

    static let base = HuggingFaceAPI.baseURL

    static func isValidRepoName(_ name: String) -> Bool {
        guard (1...96).contains(name.count), !name.hasPrefix("."), !name.hasPrefix("-"), !name.contains("..") else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    /// Uploads the files to `<account>/<name>` and returns the repo's web page.
    func upload(name: String, isPrivate: Bool, files: [FileToUpload], message: String,
                progress: @Sendable (String) -> Void = { _ in }) async throws -> URL {
        guard Self.isValidRepoName(name) else { throw UploadError.invalidName }
        progress("Checking your account")
        let account = try await whoAmI()
        let repo = "\(account)/\(name)"

        progress("Creating \(repo)")
        let (createData, createResponse) = try await http.send(Self.createRepoRequest(name: name, isPrivate: isPrivate, token: token), maxBytes: 1 << 20)
        if createResponse.statusCode != 409 { try check(createResponse, createData) } // 409: already exists (the user's own)

        var entries: [(file: FileToUpload, sha: String, size: UInt64)] = []
        for file in files {
            let size = (try FileManager.default.attributesOfItem(atPath: file.source.path)[.size] as? NSNumber)?.uint64Value ?? 0
            entries.append((file, try PythonRuntime.sha256(of: file.source), size))
        }

        let samples = try entries.map { entry -> (String, UInt64, Data) in
            let handle = try FileHandle(forReadingFrom: entry.file.source)
            defer { try? handle.close() }
            return (entry.file.pathInRepo, entry.size, try handle.read(upToCount: 512) ?? Data())
        }
        let (preData, preResponse) = try await http.send(Self.preuploadRequest(repo: repo, files: samples, token: token), maxBytes: 1 << 20)
        try check(preResponse, preData)
        let modes = Self.parseUploadModes(preData)

        for entry in entries where modes[entry.file.pathInRepo] == "lfs" {
            progress("Uploading \(entry.file.pathInRepo) (\(ByteFormatting.string(entry.size)))")
            let (batchData, batchResponse) = try await http.send(Self.lfsBatchRequest(repo: repo, oid: entry.sha, size: entry.size, token: token), maxBytes: 1 << 20)
            try check(batchResponse, batchData)
            let actions = try Self.parseLFSActions(batchData)
            if let upload = actions.upload {
                var request = URLRequest(url: upload.href)
                request.httpMethod = "PUT"
                upload.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
                let response = try await putFile(request, entry.file.source)
                guard (200..<300).contains(response.statusCode) else { throw UploadError.server("The file upload failed (HTTP \(response.statusCode)). Try again.") }
                if let verify = actions.verify {
                    var request = URLRequest(url: verify.href)
                    request.httpMethod = "POST"
                    request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Content-Type")
                    verify.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
                    if verify.href.host == Self.base.host { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                    request.httpBody = try JSONSerialization.data(withJSONObject: ["oid": entry.sha, "size": entry.size])
                    let (data, response) = try await http.send(request, maxBytes: 1 << 20)
                    try check(response, data)
                }
            }
        }

        progress("Saving the upload")
        var operations: [Operation] = []
        for entry in entries {
            if modes[entry.file.pathInRepo] == "lfs" {
                operations.append(.lfs(path: entry.file.pathInRepo, sha256: entry.sha, size: entry.size))
            } else {
                operations.append(.regular(path: entry.file.pathInRepo, content: try Data(contentsOf: entry.file.source)))
            }
        }
        let (commitData, commitResponse) = try await http.send(Self.commitRequest(repo: repo, message: message, operations: operations, token: token), maxBytes: 1 << 20)
        try check(commitResponse, commitData)
        return HuggingFaceAPI.webURL(repoID: repo)
    }

    private func whoAmI() async throws -> String {
        var request = URLRequest(url: HuggingFaceAPI.whoAmIURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.send(request, maxBytes: 1 << 20)
        try check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let name = object["name"] as? String else {
            throw UploadError.server("Hugging Face didn\u{2019}t return your account name.")
        }
        return name
    }

    private func check(_ response: HTTPURLResponse, _ data: Data) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw UploadError.server("Hugging Face refused the upload. Your token needs write access (create one at huggingface.co/settings/tokens).")
        }
        let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        throw UploadError.server("Hugging Face returned an error (HTTP \(response.statusCode))\(detail.map { ": \($0)" } ?? ".")")
    }

    // MARK: Requests (static so tests can check them)

    enum Operation: Equatable {
        case regular(path: String, content: Data)
        case lfs(path: String, sha256: String, size: UInt64)
    }

    static func authorized(_ url: URL, method: String, token: String, contentType: String = "application/json") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    static func createRepoRequest(name: String, isPrivate: Bool, token: String) -> URLRequest {
        var request = authorized(base.appendingPathComponent("api/repos/create"), method: "POST", token: token)
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["type": "model", "name": name, "private": isPrivate])
        return request
    }

    static func preuploadRequest(repo: String, files: [(path: String, size: UInt64, sample: Data)], token: String) -> URLRequest {
        var request = authorized(base.appendingPathComponent("api/models/\(repo)/preupload/main"), method: "POST", token: token)
        let list = files.map { ["path": $0.path, "size": $0.size, "sample": $0.sample.base64EncodedString()] as [String: Any] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["files": list])
        return request
    }

    static func parseUploadModes(_ data: Data) -> [String: String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = object["files"] as? [[String: Any]] else { return [:] }
        var modes: [String: String] = [:]
        for file in files {
            if let path = file["path"] as? String { modes[path] = file["uploadMode"] as? String ?? "regular" }
        }
        return modes
    }

    static func lfsBatchRequest(repo: String, oid: String, size: UInt64, token: String) -> URLRequest {
        var request = authorized(base.appendingPathComponent("\(repo).git/info/lfs/objects/batch"), method: "POST", token: token,
                                 contentType: "application/vnd.git-lfs+json")
        request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "operation": "upload", "transfers": ["basic"], "hash_algo": "sha256",
            "objects": [["oid": oid, "size": size]], "ref": ["name": "main"],
        ] as [String: Any])
        return request
    }

    struct LFSAction: Equatable {
        var href: URL
        var headers: [String: String]
    }

    static func parseLFSActions(_ data: Data) throws -> (upload: LFSAction?, verify: LFSAction?) {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (object["objects"] as? [[String: Any]])?.first else {
            throw UploadError.server("Unexpected response from Hugging Face storage.")
        }
        if let error = first["error"] as? [String: Any] {
            throw UploadError.server("Hugging Face storage refused the file: \(error["message"] as? String ?? "unknown error").")
        }
        let actions = first["actions"] as? [String: Any] ?? [:] // none: the Hub already has these bytes
        func action(_ key: String) -> LFSAction? {
            guard let entry = actions[key] as? [String: Any], let href = (entry["href"] as? String).flatMap(URL.init(string:)) else { return nil }
            return LFSAction(href: href, headers: entry["header"] as? [String: String] ?? [:])
        }
        return (action("upload"), action("verify"))
    }

    static func commitRequest(repo: String, message: String, operations: [Operation], token: String) -> URLRequest {
        var request = authorized(base.appendingPathComponent("api/models/\(repo)/commit/main"), method: "POST", token: token,
                                 contentType: "application/x-ndjson")
        request.httpBody = commitBody(message: message, operations: operations)
        return request
    }

    static func commitBody(message: String, operations: [Operation]) -> Data {
        var lines: [[String: Any]] = [["key": "header", "value": ["summary": message, "description": ""]]]
        for operation in operations {
            switch operation {
            case .regular(let path, let content):
                lines.append(["key": "file", "value": ["path": path, "encoding": "base64", "content": content.base64EncodedString()]])
            case .lfs(let path, let sha, let size):
                lines.append(["key": "lfsFile", "value": ["path": path, "algo": "sha256", "oid": sha, "size": size] as [String: Any]])
            }
        }
        var body = Data()
        for line in lines {
            body.append((try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])) ?? Data())
            body.append(0x0A)
        }
        return body
    }

    // MARK: Model card

    /// README.md for the LoRA's repo: what it is, how to trigger it, which base model it needs.
    static func modelCard(name: String, trigger: String, baseModelName: String, baseRepoID: String?,
                          architecture: ModelArchitecture, rank: Int, steps: Int, fileName: String) -> String {
        var front = ["---", "tags:", "- lora", "- text-to-image", "- diffusers", "- modelforge"]
        if let baseRepoID { front.append("base_model: \(baseRepoID)") }
        if !trigger.isEmpty { front.append("instance_prompt: \(trigger)") }
        front.append("---")
        var body = ["", "# \(name)", "",
                    "A \(architecture.title) LoRA trained on a Mac with ModelForge.", "",
                    "- Base model: \(baseRepoID.map { "[\(baseModelName)](https://huggingface.co/\($0))" } ?? baseModelName)",
                    "- Rank \(rank), \(steps) steps",
                    "- File: `\(fileName)`"]
        if !trigger.isEmpty { body += ["", "## Trigger word", "", "Include `\(trigger)` in your prompt."] }
        body += ["", "## Use with diffusers", "", "```python",
                 "pipe.load_lora_weights(\"<this repo>\", weight_name=\"\(fileName)\")", "```", "",
                 "The base model's license also applies to anything made with this LoRA.", ""]
        return (front + body).joined(separator: "\n")
    }
}
