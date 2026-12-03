import Foundation
import Security

@MainActor
final class CredentialStore {
    static let shared = CredentialStore()

    nonisolated static func sessionAccount(endpoint: URL) -> String {
        "spacelift-session:" + endpoint.absoluteString
    }

    private let readBackend: (String) throws -> String
    private let writeBackend: (String, String) throws -> Void
    private var cache: [String: Result<String, Error>] = [:]

    convenience init() {
        self.init(read: RawKeychain.read, write: RawKeychain.save)
    }

    init(read: @escaping (String) throws -> String, write: @escaping (String, String) throws -> Void) {
        readBackend = read
        writeBackend = write
    }

    func read(_ account: String) throws -> String {
        if let result = cache[account] { return try result.get() }
        let result = Result { try readBackend(account) }
        cache[account] = result
        return try result.get()
    }

    func save(_ value: String, account: String) throws {
        if case let .success(cached)? = cache[account], cached == value { return }
        try writeBackend(value, account)
        cache[account] = .success(value)
    }

    func failedRead(_ account: String) -> Bool {
        if case .failure? = cache[account] { return true }
        return false
    }

    func retryFailedReads() {
        cache = cache.filter { _, result in
            if case .failure = result { return false }
            return true
        }
    }
}

private enum RawKeychain {
    private static let service = "io.prmonitor.credentials"

    static func read(_ account: String) throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw failure("read", status: status)
        }
        return value
    }

    static func save(_ value: String, account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw failure("delete", status: status)
            }
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let result = SecItemAdd(item as CFDictionary, nil)
            guard result == errSecSuccess else { throw failure("save", status: result) }
        } else if status != errSecSuccess {
            throw failure("update", status: status)
        }
    }

    private static func failure(_ operation: String, status: OSStatus) -> ConfigurationError {
        .invalid("Keychain \(operation) failed (\(status)). Retry Keychain access in Settings.")
    }
}
