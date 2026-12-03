import Foundation

/// Scheduling only: callers retry read-only refreshes after the deadline, never inside an API request.
public struct GitHubBackoffPolicy: Sendable {
    public private(set) var retryNotBefore: Date?
    private var consecutiveFailures = 0

    public init() {}

    public func canAttempt(at now: Date, paused: Bool = false, isRefreshing: Bool = false) -> Bool {
        !paused && !isRefreshing && (retryNotBefore.map { now >= $0 } ?? true)
    }

    public mutating func beginAttempt(at now: Date, paused: Bool = false, isRefreshing: Bool = false) -> Bool {
        guard canAttempt(at: now, paused: paused, isRefreshing: isRefreshing) else { return false }
        retryNotBefore = nil
        return true
    }

    public mutating func recordFailure(_ error: Error, at now: Date, interval: TimeInterval = 60) {
        let failure: GitHubAPIError
        if let github = error as? GitHubAPIError { failure = github }
        else if let api = error as? APIError, case let .github(github) = api { failure = github }
        else { return }
        guard failure.kind == .transient || failure.kind == .rateLimited else { return }

        let base: TimeInterval = max(interval, failure.kind == .rateLimited ? 60 : 15)
        let delay = max(interval, min(900, base * pow(2, Double(consecutiveFailures))))
        consecutiveFailures = min(consecutiveFailures + 1, 6)
        var deadline = now.addingTimeInterval(delay)
        // Primary reset is authoritative only when that quota is exhausted. A secondary
        // limit can occur while primary quota remains; don't wait an unrelated full hour.
        let reset = failure.rateLimitRemaining == 0
            || (failure.kind == .rateLimited && failure.rateLimitRemaining == nil) ? failure.rateLimitReset : nil
        for serverDeadline in [failure.retryAfter, reset].compactMap({ $0 }) {
            deadline = max(deadline, serverDeadline.addingTimeInterval(2))
        }
        retryNotBefore = max(retryNotBefore ?? deadline, deadline)
    }

    public mutating func recordSuccess() {
        consecutiveFailures = 0
        retryNotBefore = nil
    }
}
