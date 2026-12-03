import Foundation
import Testing
@testable import PRMonitor

@Suite @MainActor struct MonitorCredentialsTests {
    @Test func repeatedPollingReadsEachCredentialOnlyOnce() throws {
        let backend = CredentialBackend(values: ["github": "original"])
        let store = backend.makeStore()
        #expect(backend.readAccounts.isEmpty)

        #expect(try store.read("github") == "original")
        backend.values["github"] = "external-change"
        for _ in 0..<20 {
            #expect(try store.read("github") == "original")
        }
        #expect(backend.readAccounts == ["github"])
    }

    @Test func accountsHaveIndependentCachedCredentials() throws {
        let first = CredentialStore.sessionAccount(endpoint: URL(string: "https://first.app.spacelift.io/graphql")!)
        let second = CredentialStore.sessionAccount(endpoint: URL(string: "https://second.app.spacelift.io/graphql")!)
        let backend = CredentialBackend(values: ["github": "token", first: "first-session", second: "second-session"])
        let store = backend.makeStore()

        for _ in 0..<2 {
            #expect(try store.read("github") == "token")
            #expect(try store.read(first) == "first-session")
            #expect(try store.read(second) == "second-session")
        }
        try store.save("replacement", account: first)
        #expect(try store.read(first) == "replacement")
        #expect(try store.read(second) == "second-session")
        #expect(try store.read("github") == "token")
        #expect(backend.readAccounts == ["github", first, second])
        #expect(backend.writes == [.init(value: "replacement", account: first)])
    }

    @Test func deniedReadsStayCachedEvenWhenBackendRecovers() throws {
        let backend = CredentialBackend(values: ["github": "token"])
        backend.readFailures["github"] = .denied
        let store = backend.makeStore()

        #expect(throws: CredentialFailure.denied) { try store.read("github") }
        backend.readFailures.removeValue(forKey: "github")
        for _ in 0..<20 {
            #expect(throws: CredentialFailure.denied) { try store.read("github") }
        }
        #expect(store.failedRead("github"))
        #expect(backend.readAccounts == ["github"])
    }

    @Test func explicitRetryClearsOnlyFailedReadsWithoutReadingImmediately() throws {
        let backend = CredentialBackend(values: ["github": "token", "denied": "session"])
        backend.readFailures["denied"] = .denied
        let store = backend.makeStore()
        #expect(try store.read("github") == "token")
        #expect(try store.read("missing") == "")
        #expect(throws: CredentialFailure.denied) { try store.read("denied") }
        backend.values["github"] = "external-token"
        backend.values["missing"] = "external-secret"
        backend.readFailures.removeValue(forKey: "denied")

        store.retryFailedReads()
        #expect(backend.readAccounts == ["github", "missing", "denied"])
        #expect(!store.failedRead("denied"))
        #expect(try store.read("github") == "token")
        #expect(try store.read("missing") == "")
        #expect(try store.read("denied") == "session")
        #expect(backend.readAccounts == ["github", "missing", "denied", "denied"])
    }

    @Test func missingCredentialIsCachedAndCanBeSavedLater() throws {
        let backend = CredentialBackend()
        let store = backend.makeStore()
        #expect(try store.read("github") == "")
        #expect(try store.read("github") == "")
        try store.save("", account: "github")
        #expect(backend.writes.isEmpty)

        try store.save("new-token", account: "github")
        #expect(try store.read("github") == "new-token")
        #expect(backend.values["github"] == "new-token")
        #expect(backend.readAccounts == ["github"])
        #expect(backend.writes == [.init(value: "new-token", account: "github")])
    }

    @Test func unchangedCredentialsSkipWritesAndChangedCredentialsReplaceCache() throws {
        let backend = CredentialBackend(values: ["github": "old-token"])
        let store = backend.makeStore()
        #expect(try store.read("github") == "old-token")
        try store.save("old-token", account: "github")
        #expect(backend.writes.isEmpty)

        try store.save("new-token", account: "github")
        try store.save("new-token", account: "github")
        #expect(try store.read("github") == "new-token")
        #expect(backend.values["github"] == "new-token")
        #expect(backend.readAccounts == ["github"])
        #expect(backend.writes == [.init(value: "new-token", account: "github")])
    }

    @Test func savingBeforeReadingDoesNotPromptForARead() throws {
        let backend = CredentialBackend()
        let store = backend.makeStore()
        try store.save("new-token", account: "github")
        #expect(try store.read("github") == "new-token")
        #expect(backend.readAccounts.isEmpty)
        #expect(backend.writes == [.init(value: "new-token", account: "github")])
    }

    @Test func failedReplacementPreservesOldCredentialAndCanBeRetried() throws {
        let backend = CredentialBackend(values: ["github": "old-token"])
        let store = backend.makeStore()
        #expect(try store.read("github") == "old-token")
        backend.writeFailures["github"] = .writeDenied

        #expect(throws: CredentialFailure.writeDenied) { try store.save("new-token", account: "github") }
        #expect(try store.read("github") == "old-token")
        #expect(!store.failedRead("github"))
        #expect(backend.values["github"] == "old-token")
        backend.writeFailures.removeValue(forKey: "github")
        try store.save("new-token", account: "github")
        #expect(try store.read("github") == "new-token")
        #expect(backend.values["github"] == "new-token")
        #expect(backend.readAccounts == ["github"])
        #expect(backend.writes == [
            .init(value: "new-token", account: "github"),
            .init(value: "new-token", account: "github")
        ])
    }

    @Test func failedFirstWriteDoesNotCacheTheNewSecretOrAReadFailure() throws {
        let backend = CredentialBackend(values: ["github": "existing-token"])
        backend.writeFailures["github"] = .writeDenied
        let store = backend.makeStore()

        #expect(throws: CredentialFailure.writeDenied) { try store.save("new-token", account: "github") }
        #expect(!store.failedRead("github"))
        #expect(try store.read("github") == "existing-token")
        #expect(backend.readAccounts == ["github"])
        #expect(backend.values["github"] == "existing-token")
    }

    @Test func explicitReplacementRecoversFromDeniedReadWithoutReadingAgain() throws {
        let backend = CredentialBackend()
        backend.readFailures["github"] = .denied
        let store = backend.makeStore()
        #expect(throws: CredentialFailure.denied) { try store.read("github") }

        try store.save("replacement", account: "github")
        #expect(!store.failedRead("github"))
        #expect(try store.read("github") == "replacement")
        #expect(backend.values["github"] == "replacement")
        #expect(backend.readAccounts == ["github"])
    }

    @Test func failedReplacementDoesNotClearDeniedRead() throws {
        let backend = CredentialBackend()
        backend.readFailures["github"] = .denied
        backend.writeFailures["github"] = .writeDenied
        let store = backend.makeStore()
        #expect(throws: CredentialFailure.denied) { try store.read("github") }

        #expect(throws: CredentialFailure.writeDenied) { try store.save("replacement", account: "github") }
        #expect(store.failedRead("github"))
        #expect(throws: CredentialFailure.denied) { try store.read("github") }
        #expect(backend.readAccounts == ["github"])
        #expect(backend.values["github"] == nil)
    }

    @Test func deletingCredentialCachesEmptyOnlyAfterSuccessfulWrite() throws {
        let backend = CredentialBackend(values: ["github": "old-token"])
        let store = backend.makeStore()
        #expect(try store.read("github") == "old-token")
        backend.writeFailures["github"] = .writeDenied
        #expect(throws: CredentialFailure.writeDenied) { try store.save("", account: "github") }
        #expect(try store.read("github") == "old-token")

        backend.writeFailures.removeValue(forKey: "github")
        try store.save("", account: "github")
        try store.save("", account: "github")
        #expect(try store.read("github") == "")
        #expect(backend.values["github"] == nil)
        #expect(backend.readAccounts == ["github"])
        #expect(backend.writes == [.init(value: "", account: "github"), .init(value: "", account: "github")])
    }
}

private enum CredentialFailure: Error, Equatable {
    case denied, writeDenied
}

@MainActor private final class CredentialBackend {
    struct Write: Equatable {
        let value: String
        let account: String
    }

    var values: [String: String]
    var readFailures: [String: CredentialFailure] = [:]
    var writeFailures: [String: CredentialFailure] = [:]
    var readAccounts: [String] = []
    var writes: [Write] = []

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func makeStore() -> CredentialStore {
        CredentialStore(read: read, write: write)
    }

    private func read(_ account: String) throws -> String {
        readAccounts.append(account)
        if let failure = readFailures[account] { throw failure }
        return values[account] ?? ""
    }

    private func write(_ value: String, _ account: String) throws {
        writes.append(Write(value: value, account: account))
        if let failure = writeFailures[account] { throw failure }
        if value.isEmpty {
            values.removeValue(forKey: account)
        } else {
            values[account] = value
        }
    }
}
