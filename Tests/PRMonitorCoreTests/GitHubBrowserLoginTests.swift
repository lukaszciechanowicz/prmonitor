import Darwin
import Foundation
import Testing
@testable import PRMonitorCore

@Suite(.serialized) struct GitHubBrowserLoginTests {
    @Test func deviceCodeStreamsBeforeLoginCompletesAndOnlyTokenCommandSuppliesCredential() async throws {
        let fixture = try CLIFile("""
        case "$1 $2" in
          'auth login')
            [ ! -t 0 ] || exit 10
            IFS= read -r ignored && exit 11
            for argument in "$@"; do
              case "$argument" in --git-protocol|--insecure-storage|--with-token) exit 12;; esac
            done
            printf 'not-a-token-from-login\n'
            printf 'unrelated code: XXXX-YYYY\n! First copy your one-time code: invalid\n' >&2
            printf '! First copy your one-time co' >&2
            /bin/sleep 0.02
            printf 'de: ABCD-' >&2
            /bin/sleep 0.02
            printf 'EFGH\n' >&2
            while [ ! -e "$0.release" ]; do /bin/sleep 0.01; done
            printf 'Open this URL to continue in your web browser: https://github.com/login/' >&2
            /bin/sleep 0.02
            printf 'device\n' >&2
            ;;
          'auth token')
            [ -z "${GH_TOKEN+x}" ] && [ -z "${GITHUB_TOKEN+x}" ] || exit 13
            printf 'fixture-stored-credential\n'
            printf 'a warning, not part of the credential\n' >&2
            ;;
          *) exit 14;;
        esac
        """)
        defer { fixture.remove() }
        let observed = Observations()
        let release = fixture.executable.appendingPathExtension("release")
        let login = GitHubBrowserLogin(executable: fixture.executable, loginTimeout: 2, tokenTimeout: 2,
                                       openBrowser: { observed.url($0); return true })
        let token = try await login.signIn { code in
            observed.code(code)
            try? Data().write(to: release)
        }
        #expect(token == "fixture-stored-credential")
        #expect(observed.codes == ["ABCD-EFGH"])
        #expect(observed.urls.map(\.absoluteString) == ["https://github.com/login/device"])
    }

    @Test func clipboardCodeIsRecognizedButArbitraryOutputIsNeverForwarded() async throws {
        let fixture = try CLIFile("""
        if [ "$2" = login ]; then
          printf 'secret-output\nABCD-EFGH\n! One-time code (1234-ABCD) copied to clipboard\n' >&2
          printf '! First copy your one-time code: ZZZZ-YYYY\n' >&2
        else
          printf 'fixture-credential\n'
        fi
        """)
        defer { fixture.remove() }
        let observed = Observations()
        let login = GitHubBrowserLogin(executable: fixture.executable, openBrowser: { _ in false })
        _ = try await login.signIn { observed.code($0) }
        #expect(observed.codes == ["1234-ABCD"])
        #expect(observed.urls.isEmpty)
    }

    @Test func deniedLoginDoesNotReadTokenOrExposeCLIOutput() async throws {
        let fixture = try CLIFile("""
        if [ "$2" = login ]; then
          printf 'fixture-secret-stdout\n'
          printf 'fixture-secret-stderr: access denied\n' >&2
          exit 1
        fi
        /usr/bin/touch "$0.token-read"
        printf 'fixture-wrong-credential\n'
        """)
        defer { fixture.remove() }
        let observed = Observations()
        let login = GitHubBrowserLogin(executable: fixture.executable, openBrowser: { _ in false })
        do {
            _ = try await login.signIn { observed.code($0) }
            Issue.record("Denied browser authorization unexpectedly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("did not complete"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        #expect(observed.codes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.executable.path + ".token-read"))
    }

    @Test func completedLoginStillRequiresAnActualCredential() async throws {
        let fixture = try CLIFile("""
        if [ "$2" = login ]; then exit 0; fi
        printf 'fixture-secret-expired-token\n'
        printf 'fixture-secret-refresh-failure\n' >&2
        exit 1
        """)
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable, openBrowser: { _ in false })
        do {
            _ = try await login.signIn { _ in }
            Issue.record("Failed token retrieval unexpectedly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("could not provide a credential"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
    }

    @Test(arguments: ["", "first-token\nsecond-token", "token with spaces"])
    func rejectsEmptyOrMalformedCredentials(_ value: String) async throws {
        let fixture = try CLIFile("printf '%s' \(shellQuote(value))")
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable)
        do {
            _ = try await login.existingToken()
            Issue.record("Malformed credential unexpectedly accepted")
        } catch {
            #expect(error.localizedDescription.contains("could not provide a credential"))
            #expect(!error.localizedDescription.contains("first-token"))
        }
    }

    @Test func cancellationTerminatesLoginEvenWhenItIgnoresSIGTERM() async throws {
        let fixture = try CLIFile("""
        trap '' TERM
        printf '%s' "$$" > "$0.pid"
        printf '! First copy your one-time code: ABCD-EFGH\n' >&2
        while :; do :; done
        """)
        defer { fixture.remove() }
        let observed = Observations()
        let login = GitHubBrowserLogin(executable: fixture.executable, loginTimeout: 2,
                                       openBrowser: { _ in false })
        let task = Task { try await login.signIn { observed.code($0) } }
        defer { task.cancel() }
        try await waitUntil { !observed.codes.isEmpty }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled login unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }
        try expectProcessStopped(fixture)
    }

    @Test func cancellationAlsoTerminatesCredentialRead() async throws {
        let fixture = try CLIFile("""
        trap '' TERM
        printf '%s' "$$" > "$0.pid"
        while :; do :; done
        """)
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable, tokenTimeout: 2,
                                       openBrowser: { _ in false })
        let task = Task { try await login.existingToken() }
        defer { task.cancel() }
        try await waitUntil {
            guard let text = try? String(contentsOf: fixture.executable.appendingPathExtension("pid"), encoding: .utf8) else { return false }
            return Int32(text) != nil
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled credential read unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }
        try expectProcessStopped(fixture)
    }

    @Test func cancelledTaskNeverStartsCLI() async throws {
        let fixture = try CLIFile("/usr/bin/touch \"$0.started\"; printf 'fixture-credential\\n'")
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await login.existingToken()
        }
        do {
            _ = try await task.value
            Issue.record("Already cancelled request unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.executable.path + ".started"))
    }

    @Test(arguments: [true, false])
    func timeoutsTerminateLoginAndCredentialRead(_ signingIn: Bool) async throws {
        let fixture = try CLIFile("""
        trap '' TERM
        printf '%s' "$$" > "$0.pid"
        printf 'fixture-secret-timeout\n' >&2
        while :; do :; done
        """)
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable, loginTimeout: 1, tokenTimeout: 1,
                                       openBrowser: { _ in false })
        do {
            if signingIn { _ = try await login.signIn { _ in } }
            else { _ = try await login.existingToken() }
            Issue.record("Stalled CLI unexpectedly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("timed out"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        try expectProcessStopped(fixture)
    }

    @Test func inheritedPipeWriterDoesNotDelayCredentialReadUntilEOF() async throws {
        let fixture = try CLIFile("""
        /bin/sleep 3 &
        printf '%s' "$!" > "$0.child"
        printf 'fixture-credential\n'
        """)
        defer {
            if let text = try? String(contentsOf: fixture.executable.appendingPathExtension("child"), encoding: .utf8),
               let pid = Int32(text) { kill(pid, SIGKILL) }
            fixture.remove()
        }
        let login = GitHubBrowserLogin(executable: fixture.executable, tokenTimeout: 2,
                                       openBrowser: { _ in false })
        let start = ContinuousClock.now
        let token = try await login.existingToken()
        #expect(token == "fixture-credential")
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test func oversizedOutputIsBoundedAndNeverExposed() async throws {
        let largeValue = "fixture-secret-" + String(repeating: "x", count: 70_000)
        let fixture = try CLIFile("printf '%s' \(shellQuote(largeValue))")
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable)
        do {
            _ = try await login.existingToken()
            Issue.record("Oversized credential unexpectedly accepted")
        } catch {
            #expect(error.localizedDescription.contains("unexpectedly large output"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
    }

    @Test(arguments: ["https://example.com/login/device", "https://github.com/login/device?secret=fixture-secret",
                      "https://github.com@evil.example/login/device"])
    func neverOpensUnexpectedVerificationURLs(_ url: String) async throws {
        let fixture = try CLIFile("""
        printf '! First copy your one-time code: ABCD-EFGH\n' >&2
        printf '%s\\n' \(shellQuote("Open this URL to continue in your web browser: " + url)) >&2
        """)
        defer { fixture.remove() }
        let observed = Observations()
        let login = GitHubBrowserLogin(executable: fixture.executable, openBrowser: { observed.url($0); return true })
        do {
            _ = try await login.signIn { observed.code($0) }
            Issue.record("Unexpected verification URL accepted")
        } catch {
            #expect(error.localizedDescription.contains("unexpected browser verification URL"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        #expect(observed.urls.isEmpty)
    }

    @Test func failedBrowserOpenIsNotReportedAsSuccessfulSignIn() async throws {
        let fixture = try CLIFile("""
        printf '! First copy your one-time code: ABCD-EFGH\n' >&2
        printf 'Open this URL to continue in your web browser: https://github.com/login/device\n' >&2
        """)
        defer { fixture.remove() }
        let login = GitHubBrowserLogin(executable: fixture.executable, openBrowser: { _ in false })
        do {
            _ = try await login.signIn { _ in }
            Issue.record("Failed browser open unexpectedly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("Could not open your browser"))
        }
    }

    @Test func missingCLIExplainsInstallationWithoutStartingBrowser() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("gh")
        let login = GitHubBrowserLogin(executable: path)
        do {
            _ = try await login.existingToken()
            Issue.record("Missing CLI unexpectedly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("brew install gh"))
        }
    }
}

private struct CLIFile {
    let directory: URL
    let executable: URL

    init(_ body: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PRMonitor-gh-" + UUID().uuidString)
        executable = directory.appendingPathComponent("gh")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private final class Observations: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCodes: [String] = []
    private var recordedURLs: [URL] = []
    var codes: [String] { lock.lock(); defer { lock.unlock() }; return recordedCodes }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return recordedURLs }
    func code(_ value: String) { lock.lock(); defer { lock.unlock() }; recordedCodes.append(value) }
    func url(_ value: URL) { lock.lock(); defer { lock.unlock() }; recordedURLs.append(value) }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !condition() {
        guard ContinuousClock.now < deadline else { throw FixtureError.didNotStart }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func expectProcessStopped(_ fixture: CLIFile) throws {
    let text = try String(contentsOf: fixture.executable.appendingPathExtension("pid"), encoding: .utf8)
    let pid = try #require(Int32(text))
    let result = kill(pid, 0)
    let savedErrno = errno
    #expect(result == -1)
    #expect(savedErrno == ESRCH)
}

private enum FixtureError: Error { case didNotStart }
