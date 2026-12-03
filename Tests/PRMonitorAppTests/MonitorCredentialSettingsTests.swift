import Foundation
import ServiceManagement
import Testing
@testable import PRMonitor

@Suite @MainActor struct MonitorCredentialSettingsTests {
    @Test func blankFieldsKeepExistingTokensWithoutRepeatedReadsOrWrites() async throws {
        var configuration = tokenConfiguration()
        configuration.spaceliftEnabled = true
        configuration.spaceliftAuthentication = .apiKey
        configuration.spaceliftURL = "https://fixture.app.spacelift.io"
        configuration.spaceliftKeyID = "fixture-key"
        let fixture = try SettingsCredentialFixture(configuration: configuration,
            values: ["github": "fixture-github", "spacelift": "fixture-spacelift"])
        defer { fixture.cleanup() }
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        configuration.interval = 120
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        #expect(fixture.backend.reads == ["github": 1, "spacelift": 1])
        #expect(fixture.backend.writes.isEmpty)
        #expect(fixture.backend.values["spacelift"] == "fixture-spacelift")
        #expect(fixture.store.configuration.interval == 120)
    }

    @Test func disabledSpaceliftDoesNotReadOrDeleteItsSavedSecret() async throws {
        var configuration = tokenConfiguration()
        configuration.spaceliftAuthentication = .apiKey
        let fixture = try SettingsCredentialFixture(configuration: configuration,
            values: ["github": "fixture-github", "spacelift": "fixture-spacelift"])
        defer { fixture.cleanup() }
        fixture.backend.denied.insert("spacelift")
        configuration.interval = 90
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        #expect(fixture.backend.reads == ["github": 1])
        #expect(fixture.backend.writes.isEmpty)
        #expect(fixture.backend.values["spacelift"] == "fixture-spacelift")
        #expect(fixture.store.configuration.interval == 90)
    }

    @Test func savedBrowserSessionIsKeptWithoutBeingRewritten() async throws {
        var configuration = tokenConfiguration()
        configuration.spaceliftEnabled = true
        configuration.spaceliftURL = "https://fixture.app.spacelift.io"
        let account = CredentialStore.sessionAccount(endpoint: try configuration.spaceliftEndpoint())
        let fixture = try SettingsCredentialFixture(configuration: configuration,
            values: ["github": "fixture-github", account: "fixture-session"])
        defer { fixture.cleanup() }
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        configuration.interval = 90
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        #expect(fixture.backend.reads == ["github": 1, account: 1])
        #expect(fixture.backend.writes.isEmpty)
        #expect(try fixture.credentials.read(account) == "fixture-session")
        #expect(fixture.store.configuration.interval == 90)
    }

    @Test func explicitReplacementRecoversAfterDeniedAccess() async throws {
        let configuration = tokenConfiguration()
        let fixture = try SettingsCredentialFixture(configuration: configuration, values: ["github": "fixture-old"])
        defer { fixture.cleanup() }
        fixture.backend.denied.insert("github")
        #expect(throws: SettingsCredentialFailure.denied) { try fixture.credentials.read("github") }
        #expect(fixture.store.credentialAccessRequired)
        try await fixture.store.save(configuration, githubToken: "fixture-new", spaceliftSecret: "", spaceliftSession: nil)
        #expect(!fixture.store.credentialAccessRequired)
        #expect(try fixture.credentials.read("github") == "fixture-new")
        #expect(fixture.backend.reads == ["github": 1])
        #expect(fixture.backend.writes == ["github"])
    }

    @Test func deniedAccessWaitsForExplicitRetryInsteadOfPromptingAgain() async throws {
        let configuration = tokenConfiguration()
        let fixture = try SettingsCredentialFixture(configuration: configuration, values: ["github": "fixture-github"])
        defer { fixture.cleanup() }
        fixture.backend.denied.insert("github")
        for _ in 0..<3 {
            await #expect(throws: SettingsCredentialFailure.denied) {
                try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
            }
        }
        #expect(fixture.backend.reads == ["github": 1])
        #expect(fixture.store.credentialAccessRequired)
        fixture.backend.denied.remove("github")
        fixture.store.retryCredentialAccess()
        try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        #expect(fixture.backend.reads == ["github": 2])
        #expect(!fixture.store.credentialAccessRequired)
        #expect(fixture.store.paused)
    }

    @Test func failedWriteKeepsTheOldCredentialAndConfiguration() async throws {
        var configuration = tokenConfiguration()
        let fixture = try SettingsCredentialFixture(configuration: configuration, values: ["github": "fixture-old"])
        defer { fixture.cleanup() }
        _ = try fixture.credentials.read("github")
        fixture.backend.failWrites = true
        configuration.interval = 120
        await #expect(throws: SettingsCredentialFailure.writeDenied) {
            try await fixture.store.save(configuration, githubToken: "fixture-new", spaceliftSecret: "", spaceliftSession: nil)
        }
        #expect(fixture.store.configuration.interval == 60)
        #expect(try fixture.credentials.read("github") == "fixture-old")
        #expect(fixture.backend.values["github"] == "fixture-old")
    }

    @Test func blankTokenWithoutASavedCredentialCannotSave() async throws {
        var configuration = tokenConfiguration()
        let fixture = try SettingsCredentialFixture(configuration: configuration, values: [:])
        defer { fixture.cleanup() }
        configuration.interval = 120
        await #expect(throws: ConfigurationError.self) {
            try await fixture.store.save(configuration, githubToken: "", spaceliftSecret: "", spaceliftSession: nil)
        }
        #expect(fixture.store.configuration.interval == 60)
        #expect(fixture.backend.writes.isEmpty)
    }

    private func tokenConfiguration() -> Configuration {
        var configuration = Configuration()
        configuration.githubAuthentication = .token
        configuration.launchAtLogin = SMAppService.mainApp.status == .enabled
        return configuration
    }
}

private enum SettingsCredentialFailure: Error, Equatable { case denied, writeDenied }

@MainActor private final class SettingsCredentialBackend {
    var values: [String: String]
    var reads: [String: Int] = [:]
    var writes: [String] = []
    var denied = Set<String>()
    var failWrites = false
    init(values: [String: String]) { self.values = values }
    func credentials() -> CredentialStore {
        CredentialStore(read: { [self] account in
            reads[account, default: 0] += 1
            if denied.contains(account) { throw SettingsCredentialFailure.denied }
            return values[account] ?? ""
        }, write: { [self] value, account in
            writes.append(account)
            if failWrites { throw SettingsCredentialFailure.writeDenied }
            values[account] = value
        })
    }
}

@MainActor private final class SettingsCredentialFixture {
    let backend: SettingsCredentialBackend
    let credentials: CredentialStore
    let store: MonitorStore
    private let defaults: UserDefaults
    private let suite = "io.prmonitor.settings-test." + UUID().uuidString
    init(configuration: Configuration, values: [String: String]) throws {
        backend = SettingsCredentialBackend(values: values)
        credentials = backend.credentials()
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(try JSONEncoder().encode(configuration), forKey: "configuration")
        store = MonitorStore(defaults: defaults, credentials: credentials)
        store.togglePause() // Save must not start network requests or real credential reads in these tests.
    }
    func cleanup() { defaults.removePersistentDomain(forName: suite) }
}
