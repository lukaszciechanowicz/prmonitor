import AppKit
import Darwin
import Foundation

/// Uses the installed GitHub CLI's OAuth application and credential store.
/// Browser mode deliberately ignores GH_TOKEN/GITHUB_TOKEN, including when reading credentials.
public struct GitHubBrowserLogin: Sendable {
    private let executable: URL?
    private let loginTimeout: TimeInterval
    private let tokenTimeout: TimeInterval
    private let openBrowser: @Sendable (URL) -> Bool

    public init(executable: URL? = nil) {
        self.executable = executable ?? ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
        loginTimeout = 15 * 60
        tokenTimeout = 30
        openBrowser = { NSWorkspace.shared.open($0) }
    }

    // Allows deterministic subprocess tests without launching a real browser or waiting minutes.
    init(executable: URL, loginTimeout: TimeInterval = 15 * 60, tokenTimeout: TimeInterval = 30,
         openBrowser: @escaping @Sendable (URL) -> Bool) {
        self.executable = executable
        self.loginTimeout = loginTimeout
        self.tokenTimeout = tokenTimeout
        self.openBrowser = openBrowser
    }

    /// Reads the active github.com account; current gh versions also refresh refreshable tokens.
    /// A returned credential can still lack organization SSO approval or API permissions.
    public func existingToken() async throws -> String {
        let output = try await run(arguments: ["auth", "token", "--hostname", "github.com"],
                                   timeout: tokenTimeout, onCode: nil)
        let token = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw GitHubLoginError.tokenUnavailable
        }
        return token
    }

    /// Reports only the actual device code printed by gh, never its other output or credentials.
    public func signIn(onCode: @escaping @Sendable (String) -> Void) async throws -> String {
        // Omitting --git-protocol preserves the user's configured protocol. Noninteractive login
        // avoids credential-helper prompts; --skip-ssh-key also prohibits SSH key upload prompts.
        _ = try await run(arguments: ["auth", "login", "--web", "--hostname", "github.com", "--skip-ssh-key"],
                          timeout: loginTimeout, onCode: onCode)
        try Task.checkCancellation()
        return try await existingToken()
    }

    private func run(arguments: [String], timeout: TimeInterval,
                     onCode: (@Sendable (String) -> Void)?) async throws -> Data {
        try Task.checkCancellation()
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw GitHubLoginError.missingCLI
        }
        let command = GitHubLoginProcess(executable: executable, arguments: arguments, timeout: timeout,
                                         onCode: onCode, openBrowser: openBrowser)
        return try await withTaskCancellationHandler(operation: {
            try await command.run()
        }, onCancel: { command.cancel() })
    }
}

private enum GitHubLoginError: LocalizedError {
    case missingCLI, launchFailed, loginFailed, tokenUnavailable, timedOut, outputLimit
    case browserUnavailable, unexpectedVerificationURL

    var errorDescription: String? {
        switch self {
        case .missingCLI: return "GitHub CLI is required. Install it with brew install gh, then try again."
        case .launchFailed: return "Could not start GitHub CLI. Check its installation and try again."
        case .loginFailed: return "GitHub browser sign-in did not complete. Try again and approve GitHub CLI and organization SSO access in your browser."
        case .tokenUnavailable: return "GitHub CLI could not provide a credential. Sign in again; check account access and expired sessions."
        case .timedOut: return "GitHub CLI timed out. Try signing in again."
        case .outputLimit: return "GitHub CLI returned unexpectedly large output. Check its installation."
        case .browserUnavailable: return "Could not open your browser for GitHub sign-in. Check your default browser and try again."
        case .unexpectedVerificationURL: return "GitHub CLI returned an unexpected browser verification URL. Update GitHub CLI and try again."
        }
    }
}

/// All mutable state, pipe reads, and completion are confined to queue. No CLI output enters errors.
private final class GitHubLoginProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PRMonitor.GitHubBrowserLogin")
    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let timeout: TimeInterval
    private let onCode: (@Sendable (String) -> Void)?
    private let openBrowser: @Sendable (URL) -> Bool
    private var sources: [DispatchSourceRead] = []
    private var continuation: CheckedContinuation<Data, Error>?
    private var deadline: DispatchWorkItem?
    private var escalation: DispatchWorkItem?
    private var cancelled = false
    private var stopError: Error?
    private var output = Data()
    private var pendingLine = Data()
    private var byteCounts = [0, 0]
    private var reportedCode: String?
    private var openedBrowser = false
    private static let outputLimit = 64 * 1024
    private static let codePattern = try! NSRegularExpression(
        pattern: #"^(?:! )?(?:First copy your one-time code: ([A-Z0-9]{4}-[A-Z0-9]{4})|One-time code \(([A-Z0-9]{4}-[A-Z0-9]{4})\) copied to clipboard)$"#)

    init(executable: URL, arguments: [String], timeout: TimeInterval,
         onCode: (@Sendable (String) -> Void)?, openBrowser: @escaping @Sendable (URL) -> Bool) {
        self.timeout = timeout
        self.onCode = onCode
        self.openBrowser = openBrowser
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Otherwise gh login rejects the environment override, and auth token can silently return
        // a different account's token instead of the browser-authenticated stored credential.
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
                    "GH_DEBUG", "DEBUG", "GH_FORCE_TTY", "CLICOLOR_FORCE"] {
            environment.removeValue(forKey: key)
        }
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        environment["CLICOLOR"] = "0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
    }

    func run() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.start(continuation) }
        }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            if self.continuation != nil { self.stop(CancellationError()) }
        }
    }

    private func start(_ continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
        guard !cancelled else { finish(.failure(CancellationError())); return }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.exited() }
        }
        do {
            try process.run()
        } catch {
            finish(.failure(GitHubLoginError.launchFailed))
            return
        }
        // Nonblocking reads cannot hold cancellation hostage, even if a descendant inherits pipes.
        for (index, pipe) in [stdout, stderr].enumerated() {
            let handle = pipe.fileHandleForReading
            let fd = handle.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.drain(index: index, fd: fd) }
            source.setCancelHandler { try? handle.close() }
            sources.append(source)
            source.resume()
            try? pipe.fileHandleForWriting.close()
        }
        let deadline = DispatchWorkItem { [weak self] in self?.stop(GitHubLoginError.timedOut) }
        self.deadline = deadline
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

    private var readBuffer = [UInt8](repeating: 0, count: 4096)

    private func drain(index: Int, fd: Int32) {
        guard continuation != nil else { return }
        // Bound each queue turn so noisy output cannot starve the timeout/cancellation handlers.
        for _ in 0..<16 {
            let count = readBuffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { sources[index].cancel(); return }
            if count < 0 { return }
            byteCounts[index] += count
            guard byteCounts[index] <= Self.outputLimit else {
                stop(GitHubLoginError.outputLimit)
                return
            }
            if index == 0 {
                if onCode == nil { output.append(contentsOf: readBuffer.prefix(count)) }
            } else if onCode != nil, stopError == nil {
                pendingLine.append(contentsOf: readBuffer.prefix(count))
                while let newline = pendingLine.firstIndex(of: 10) {
                    let line = String(decoding: pendingLine[..<newline], as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    pendingLine.removeSubrange(...newline)
                    consume(line)
                    if stopError != nil { return }
                }
            }
        }
    }

    private func consume(_ line: String) {
        if reportedCode == nil,
           let match = Self.codePattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
            let capture = match.range(at: 1).location == NSNotFound ? 2 : 1
            if let range = Range(match.range(at: capture), in: line) {
                let code = String(line[range])
                reportedCode = code
                onCode?(code)
            }
        }
        // gh intentionally does not launch a browser when stdin is not a TTY. Open only the
        // verification URL from its real device flow, never a synthesized login URL.
        let prefix = "Open this URL to continue in your web browser: "
        if !openedBrowser, line.hasPrefix(prefix) {
            guard reportedCode != nil,
                  let url = URL(string: String(line.dropFirst(prefix.count))),
                  url.scheme == "https", url.host == "github.com", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, url.path == "/login/device",
                  url.query == nil, url.fragment == nil else {
                stop(GitHubLoginError.unexpectedVerificationURL)
                return
            }
            openedBrowser = true
            if !openBrowser(url) { stop(GitHubLoginError.browserUnavailable) }
        }
    }

    private func stop(_ error: Error) {
        guard continuation != nil, stopError == nil else { return }
        stopError = error
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGTERM)
        let escalation = DispatchWorkItem { [weak self] in
            guard let self, self.continuation != nil, self.process.isRunning else { return }
            kill(self.process.processIdentifier, SIGKILL)
        }
        self.escalation = escalation
        queue.asyncAfter(deadline: .now() + 0.25, execute: escalation)
    }

    private func exited() {
        guard continuation != nil else { return }
        // Read trailing bytes before closing, without waiting for EOF from inherited pipe writers.
        for (index, pipe) in [stdout, stderr].enumerated() where !sources[index].isCancelled {
            drain(index: index, fd: pipe.fileHandleForReading.fileDescriptor)
        }
        if !pendingLine.isEmpty, onCode != nil, stopError == nil {
            consume(String(decoding: pendingLine, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let stopError { finish(.failure(stopError)) }
        else if process.terminationReason == .exit && process.terminationStatus == 0 { finish(.success(output)) }
        else { finish(.failure(onCode == nil ? GitHubLoginError.tokenUnavailable : GitHubLoginError.loginFailed)) }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        escalation?.cancel()
        process.terminationHandler = nil
        if sources.isEmpty {
            for pipe in [stdout, stderr] {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        } else {
            for source in sources { source.cancel() }
        }
        sources.removeAll()
        continuation.resume(with: result)
    }
}
