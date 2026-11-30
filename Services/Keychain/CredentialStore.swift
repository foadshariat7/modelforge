import Foundation
import Security

/// Stores tokens and API keys in the macOS Keychain, never in UserDefaults or files.
///
/// Values are cached in memory after the first read so background tasks
/// (header reads, downloads) don't hit the Keychain on every request.
nonisolated final class CredentialStore: @unchecked Sendable {
    enum Account: String {
        case huggingFace = "huggingface-token"
        case civitai = "civitai-api-key"
        case replicate = "replicate-api-token"
        case fal = "fal-api-key"
        case runpod = "runpod-api-key"
    }

    private let service: String
    private let lock = NSLock()
    private var cache: [Account: String?] = [:]

    init(service: String = Bundle.main.bundleIdentifier ?? "app.modelforge.ModelForge") {
        self.service = service
    }

    var huggingFaceToken: String? { value(for: .huggingFace) }
    var civitaiKey: String? { value(for: .civitai) }

    func value(for account: Account) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[account] { return cached }
        let loaded = Self.read(service: service, account: account.rawValue)
        cache[account] = .some(loaded)
        return loaded
    }

    func set(_ value: String?, for account: Account) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            try Self.write(trimmed, service: service, account: account.rawValue)
            cache[account] = .some(trimmed)
        } else {
            try Self.delete(service: service, account: account.rawValue)
            cache[account] = .some(nil)
        }
    }

    // MARK: Keychain primitives

    enum KeychainError: LocalizedError {
        case status(OSStatus)
        var errorDescription: String? {
            if case .status(let status) = self {
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
                return "Keychain: \(message)"
            }
            return nil
        }
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func read(service: String, account: String) -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ value: String, service: String, account: String) throws {
        let data = Data(value.utf8)
        let query = baseQuery(service: service, account: account)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecAttrLabel as String] = "ModelForge \(account)"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    private static func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
