import Foundation
import Testing
@testable import PRMonitor

@Suite struct ConfigurationTests {
    @Test func existingConfigurationKeepsTokenAndAPIKeyModes() throws {
        let old = Data(#"{"repositories":"org/repo","interval":90,"blinking":false,"sound":false,"spaceliftEnabled":true,"spaceliftURL":"https://account.app.spacelift.io","spaceliftKeyID":"key","launchAtLogin":false}"#.utf8)
        let config = try JSONDecoder().decode(Configuration.self, from: old)
        #expect(config.githubAuth == .token)
        #expect(config.spaceliftAuth == .apiKey)
        #expect(config.interval == 90)
        #expect(config.repositoryList == ["org/repo"])
    }
    @Test func newBrowserConfigurationDoesNotRequireSpaceliftAPIKey() throws {
        var config = Configuration()
        config.spaceliftEnabled = true
        config.spaceliftURL = "https://account.app.spacelift.io/"
        #expect(config.githubAuth == .browser)
        #expect(config.spaceliftAuth == .browser)
        try config.validate()
        #expect(try config.spaceliftEndpoint().absoluteString == "https://account.app.spacelift.io/graphql")
        config.spaceliftAuthentication = .apiKey
        #expect(throws: ConfigurationError.self) { try config.validate() }
    }
    @Test func sessionsAreBoundToTheExactAccountEndpoint() throws {
        var a = Configuration(); a.spaceliftURL = "https://a.app.spacelift.io"
        var b = Configuration(); b.spaceliftURL = "https://b.app.spacelift.io/graphql"
        #expect(try CredentialStore.sessionAccount(endpoint: a.spaceliftEndpoint()) != CredentialStore.sessionAccount(endpoint: b.spaceliftEndpoint()))
        a.spaceliftURL = "https://a.app.spacelift.io/graphql"
        #expect(try CredentialStore.sessionAccount(endpoint: a.spaceliftEndpoint()) == "spacelift-session:https://a.app.spacelift.io/graphql")
    }
    @Test func rejectsUnsafeAccountURLsAndInvalidPollingIntervals() {
        for url in ["http://account.app.spacelift.io", "https://user:pass@account.app.spacelift.io", "https://account.app.spacelift.io/graphql?token=bad", "https://account.app.spacelift.io/other"] {
            var config = Configuration(); config.spaceliftEnabled = true; config.spaceliftURL = url
            #expect(throws: ConfigurationError.self) { try config.validate() }
        }
        for interval in [Double.nan, .infinity, 0, 14, 3601] {
            var config = Configuration(); config.interval = interval
            #expect(throws: ConfigurationError.self) { try config.validate() }
        }
    }
}
