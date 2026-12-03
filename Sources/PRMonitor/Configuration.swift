import AppKit
import Foundation
import Security
import ServiceManagement

enum GitHubAuthentication: String, Codable {
    case browser, token
}

enum SpaceliftAuthentication: String, Codable {
    case browser, apiKey
}

struct Configuration: Codable, Equatable {
    var repositories = ""
    var interval: Double = 60
    var blinking = true
    var sound = true
    var spaceliftEnabled = false
    var spaceliftURL = ""
    var spaceliftKeyID = ""
    var launchAtLogin = false
    // Optional fields preserve settings written before browser authentication existed.
    var githubAuthentication: GitHubAuthentication? = .browser
    var spaceliftAuthentication: SpaceliftAuthentication? = .browser
    var githubAuth: GitHubAuthentication { githubAuthentication ?? .token }
    var spaceliftAuth: SpaceliftAuthentication { spaceliftAuthentication ?? .apiKey }

    var repositoryList: [String] {
        Array(Set(repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })).sorted()
    }
    func validate() throws {
        guard interval.isFinite, (15...3600).contains(interval) else {
            throw ConfigurationError.invalid("Choose a polling interval between 15 and 3600 seconds.")
        }
        for repo in repositoryList {
            let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }) else {
                throw ConfigurationError.invalid("Use owner/repository names, separated by commas or new lines.")
            }
        }
        if spaceliftEnabled {
            _ = try spaceliftEndpoint()
            guard spaceliftAuth != .apiKey || !spaceliftKeyID.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ConfigurationError.invalid("Enter the Spacelift API key ID.")
            }
        }
    }
    func spaceliftEndpoint() throws -> URL {
        guard var parts = URLComponents(string: spaceliftURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" || parts.path == "/graphql" else {
            throw ConfigurationError.invalid("Use an HTTPS Spacelift account URL, e.g. https://company.app.spacelift.io.")
        }
        parts.path = "/graphql"
        guard let url = parts.url else { throw ConfigurationError.invalid("Invalid Spacelift URL.") }
        return url
    }
}

enum ConfigurationError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case let .invalid(message) = self { return message }; return nil }
}

enum CredentialStore {
    private static let service = "io.prmonitor.credentials"
    static func sessionAccount(endpoint: URL) -> String { "spacelift-session:" + endpoint.absoluteString }
    static func read(_ account: String) throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw ConfigurationError.invalid("Keychain read failed (\(status)).")
        }
        return value
    }
    static func save(_ value: String, account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw ConfigurationError.invalid("Keychain delete failed (\(status)).")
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
            guard result == errSecSuccess else { throw ConfigurationError.invalid("Keychain save failed (\(result)).") }
        } else if status != errSecSuccess {
            throw ConfigurationError.invalid("Keychain update failed (\(status)).")
        }
    }
}

