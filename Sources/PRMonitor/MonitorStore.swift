import AppKit
import Combine
import PRMonitorCore
import ServiceManagement

@MainActor
final class MonitorStore: ObservableObject {
    @Published private(set) var configuration: Configuration
    @Published private(set) var prs: [PullRequest] = []
    @Published private(set) var runs: [StackRun] = []
    @Published private(set) var errors: [String] = []
    @Published private(set) var login = ""
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var retryNotBefore: Date?
    @Published private(set) var paused = false
    @Published private(set) var needsSetup = false
    var openSettings: (() -> Void)?
    var openAbout: (() -> Void)?
    private var loop: Task<Void, Never>?
    private var githubBackoff = GitHubBackoffPolicy()
    private var generation = UUID()
    private var previousFingerprint: String?
    private var click: NSSound?
    private let defaults: UserDefaults
    private let credentials: CredentialStore

    init(defaults: UserDefaults = .standard, credentials: CredentialStore? = nil) {
        self.credentials = credentials ?? .shared
        self.defaults = defaults
        if let data = defaults.data(forKey: "configuration"), let saved = try? JSONDecoder().decode(Configuration.self, from: data) {
            configuration = saved
        } else { configuration = Configuration() }
        click = Self.makeClick()
    }
    var signal: Signal { MonitorSummary.signal(prs: prs, runs: runs, hasError: !errors.isEmpty) }
    var statusText: String {
        if paused { return "Checks paused" }
        if isRefreshing { return "Checking…" }
        if needsSetup { return "Connect your GitHub account" }
        if !errors.isEmpty { return "Could not refresh · showing last known data" }
        if prs.isEmpty && runs.isEmpty { return "No open pull requests or stacks needing attention" }
        return "\(prs.count) open PRs · \(runs.count) Spacelift runs"
    }
    var credentialAccessRequired: Bool {
        if configuration.githubAuth == .token && credentials.failedRead("github") { return true }
        guard configuration.spaceliftEnabled else { return false }
        if configuration.spaceliftAuth == .apiKey { return credentials.failedRead("spacelift") }
        guard let endpoint = try? configuration.spaceliftEndpoint() else { return false }
        return credentials.failedRead(CredentialStore.sessionAccount(endpoint: endpoint))
    }
    func retryCredentialAccess() {
        credentials.retryFailedReads()
        restart()
    }
    var canRefresh: Bool {
        githubBackoff.canAttempt(at: Date(), paused: paused, isRefreshing: isRefreshing)
    }
    func playClick() { click?.play() }
    func start() { restart() }
    func restart() {
        loop?.cancel()
        generation = UUID(); isRefreshing = false
        guard !paused else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let deadline = self.retryNotBefore {
                    let delay = deadline.timeIntervalSinceNow
                    if delay > 0 {
                        do { try await Task.sleep(for: .seconds(delay)) }
                        catch { return }
                    }
                }
                guard !Task.isCancelled else { return }
                await self.refresh()
                let delay = self.retryNotBefore.map { max(0, $0.timeIntervalSinceNow) }
                    ?? self.configuration.interval
                do { try await Task.sleep(for: .seconds(max(1, delay))) }
                catch { return }
            }
        }
    }
    func refreshNow() {
        guard canRefresh else { return }
        restart()
    }
    func togglePause() {
        paused.toggle()
        restart()
    }
    func save(_ value: Configuration, githubToken: String, spaceliftSecret: String,
              spaceliftSession: String?) async throws {
        try value.validate()
        let token = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.githubAuth == .browser {
            _ = try await GitHubBrowserLogin().existingToken()
        } else if token.isEmpty {
            guard try !credentials.read("github").isEmpty else {
                throw ConfigurationError.invalid("Enter a GitHub token or sign in with your browser.")
            }
        }
        var sessionAccount: String?
        if value.spaceliftEnabled {
            if value.spaceliftAuth == .browser {
                let account = CredentialStore.sessionAccount(endpoint: try value.spaceliftEndpoint())
                sessionAccount = account
                let session = try spaceliftSession ?? credentials.read(account)
                guard !session.isEmpty else { throw ConfigurationError.invalid("Sign in to Spacelift in your browser first.") }
            } else if spaceliftSecret.isEmpty {
                guard try !credentials.read("spacelift").isEmpty else {
                    throw ConfigurationError.invalid("Enter the Spacelift API key secret.")
                }
            }
        }
        if value.launchAtLogin != (SMAppService.mainApp.status == .enabled) {
            if value.launchAtLogin { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        }
        if value.githubAuth == .token && !token.isEmpty { try credentials.save(token, account: "github") }
        if value.spaceliftEnabled && value.spaceliftAuth == .apiKey && !spaceliftSecret.isEmpty {
            try credentials.save(spaceliftSecret, account: "spacelift")
        }
        if let account = sessionAccount, let session = spaceliftSession {
            try credentials.save(session, account: account)
        }
        let scopeChanged = configuration.repositories != value.repositories || configuration.spaceliftURL != value.spaceliftURL
            || configuration.githubAuth != value.githubAuth
        configuration = value
        defaults.set(try JSONEncoder().encode(value), forKey: "configuration")
        if scopeChanged { prs = []; runs = []; login = ""; lastUpdated = nil }
        if !value.spaceliftEnabled { runs = [] }
        errors = []; needsSetup = false; previousFingerprint = nil
        restart()
    }
    func resetStackLinks() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("stacks:") || key.hasPrefix("stackPRs:") {
            defaults.removeObject(forKey: key)
        }
        runs = []
        restart()
    }
    private func refresh() async {
        guard !Task.isCancelled,
              githubBackoff.beginAttempt(at: Date(), paused: paused, isRefreshing: isRefreshing) else { return }
        retryNotBefore = nil
        isRefreshing = true
        let current = generation
        defer { if current == generation { isRefreshing = false } }
        var nextErrors: [String] = []
        do {
            let token: String
            if configuration.githubAuth == .browser { token = try await GitHubBrowserLogin().existingToken() }
            else { token = try credentials.read("github") }
            guard !token.isEmpty else {
                needsSetup = true
                errors = []
                return
            }
            needsSetup = false
            let snapshot = try await GitHubClient(token: token).fetch(
                repositories: configuration.repositoryList, includeRecentlyClosed: configuration.spaceliftEnabled)
            try Task.checkCancellation()
            guard current == generation else { return }
            githubBackoff.recordSuccess()
            retryNotBefore = nil
            prs = snapshot.open; login = snapshot.login
            runs.removeAll { run in
                guard let id = run.pullRequestID else { return false }
                return snapshot.ignoredDraftIDs.contains(id)
            }
            if configuration.spaceliftEnabled {
                do {
                    let endpoint = try configuration.spaceliftEndpoint()
                    let client: SpaceliftClient
                    if configuration.spaceliftAuth == .browser {
                        let session = try credentials.read(CredentialStore.sessionAccount(endpoint: endpoint))
                        guard !session.isEmpty else { throw ConfigurationError.invalid("Sign in to Spacelift in Settings.") }
                        client = SpaceliftClient(endpoint: endpoint, bearerToken: session)
                    } else {
                        let secret = try credentials.read("spacelift")
                        guard !secret.isEmpty else { throw ConfigurationError.invalid("Spacelift API secret is missing.") }
                        client = SpaceliftClient(endpoint: endpoint, keyID: configuration.spaceliftKeyID, keySecret: secret)
                    }
                    let scope = endpoint.absoluteString + "|" + login + "|" + configuration.repositoryList.joined(separator: ",")
                    let tracked = Set(defaults.stringArray(forKey: "stacks:" + scope) ?? [])
                    let saved = defaults.data(forKey: "stackPRs:" + scope)
                        .flatMap { try? JSONDecoder().decode([PullRequest].self, from: $0) } ?? []
                    let correlations = StackAssociations.prepare(current: snapshot.open + snapshot.recentlyClosed,
                                                                 saved: saved, ignoredDraftIDs: snapshot.ignoredDraftIDs)
                    let allRuns = try await client.fetch(pullRequests: correlations, trackedStackIDs: tracked)
                    try Task.checkCancellation()
                    guard current == generation else { return }
                    defaults.set(Array(tracked.union(allRuns.map(\.stackID))).sorted(), forKey: "stacks:" + scope)
                    defaults.set(try JSONEncoder().encode(StackAssociations.unresolved(prs: correlations, runs: allRuns)),
                                 forKey: "stackPRs:" + scope)
                    runs = allRuns.filter { $0.signal != .success && $0.signal != .idle }
                } catch is CancellationError { return }
                catch {
                    guard current == generation, !Task.isCancelled else { return }
                    nextErrors.append("Spacelift: \(error.localizedDescription)")
                }
            } else { runs = [] }
            lastUpdated = Date()
        } catch is CancellationError { return }
        catch {
            guard current == generation, !Task.isCancelled else { return }
            githubBackoff.recordFailure(error, at: Date(), interval: configuration.interval)
            retryNotBefore = githubBackoff.retryNotBefore
            nextErrors.append("GitHub: \(error.localizedDescription)")
        }
        guard current == generation, !Task.isCancelled else { return }
        errors = nextErrors
        let fingerprint = MonitorSummary.fingerprint(prs: prs, runs: runs) + ":error=\(!errors.isEmpty)"
        if let previousFingerprint, previousFingerprint != fingerprint, configuration.sound { playClick() }
        previousFingerprint = fingerprint
    }
    // A short, tapered, low-amplitude click; no loud system alert sound.
    private static func makeClick() -> NSSound? {
        let rate = 22050
        let count = 440
        var pcm = Data()
        func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            let envelope = pow(1 - Double(i) / Double(count), 4)
            let sample = Int16(sin(t * 2 * .pi * 1400) * envelope * 1600)
            append(sample, to: &pcm)
        }
        var wav = Data("RIFF".utf8)
        append(UInt32(36 + pcm.count), to: &wav)
        wav.append(Data("WAVEfmt ".utf8))
        append(UInt32(16), to: &wav); append(UInt16(1), to: &wav); append(UInt16(1), to: &wav)
        append(UInt32(rate), to: &wav); append(UInt32(rate * 2), to: &wav)
        append(UInt16(2), to: &wav); append(UInt16(16), to: &wav)
        wav.append(Data("data".utf8)); append(UInt32(pcm.count), to: &wav); wav.append(pcm)
        let sound = NSSound(data: wav)
        sound?.volume = 0.18
        return sound
    }
}
