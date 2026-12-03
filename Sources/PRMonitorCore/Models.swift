import Foundation

public enum Signal: String, Codable, Sendable {
    case idle, success, waiting, running, failure, unknown
}

public struct Check: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var signal: Signal
    public var detail: String
    public var url: URL?
    public init(id: String, name: String, signal: Signal, detail: String = "", url: URL? = nil) {
        self.id = id; self.name = name; self.signal = signal; self.detail = detail; self.url = url
    }
}

public struct PullRequestApproval: Codable, Identifiable, Equatable, Sendable {
    public var login: String
    public var avatarURL: URL
    public var profileURL: URL
    public var commitSHA: String
    public var id: String { login.lowercased() }
    public init(login: String, avatarURL: URL, profileURL: URL, commitSHA: String) {
        self.login = login; self.avatarURL = avatarURL; self.profileURL = profileURL; self.commitSHA = commitSHA
    }
}

public struct PullRequest: Codable, Identifiable, Equatable, Sendable {
    public var id: String { "\(repository)#\(number)" }
    public var repository: String
    public var number: Int
    public var title: String
    public var url: URL
    public var headSHA: String
    public var branch: String
    public var state: String
    public var reviewDecision: String
    public var isDraft: Bool
    public var checks: [Check]
    public var approvals: [PullRequestApproval]
    public init(repository: String, number: Int, title: String, url: URL, headSHA: String, branch: String,
                state: String = "OPEN", reviewDecision: String = "", isDraft: Bool = false, checks: [Check] = [],
                approvals: [PullRequestApproval] = []) {
        self.repository = repository; self.number = number; self.title = title; self.url = url
        self.headSHA = headSHA; self.branch = branch; self.state = state; self.reviewDecision = reviewDecision
        self.isDraft = isDraft; self.checks = checks; self.approvals = approvals
    }

    private enum CodingKeys: String, CodingKey {
        case repository, number, title, url, headSHA, branch, state, reviewDecision, isDraft, checks, approvals
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repository = try container.decode(String.self, forKey: .repository)
        number = try container.decode(Int.self, forKey: .number)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decode(URL.self, forKey: .url)
        headSHA = try container.decode(String.self, forKey: .headSHA)
        branch = try container.decode(String.self, forKey: .branch)
        state = try container.decode(String.self, forKey: .state)
        reviewDecision = try container.decode(String.self, forKey: .reviewDecision)
        isDraft = try container.decode(Bool.self, forKey: .isDraft)
        checks = try container.decode([Check].self, forKey: .checks)
        approvals = try container.contains(.approvals)
            ? container.decode([PullRequestApproval].self, forKey: .approvals) : []
    }
    public var signal: Signal {
        if checks.contains(where: { $0.signal == .failure }) { return .failure }
        if checks.contains(where: { [.running, .waiting, .unknown].contains($0.signal) }) { return .waiting }
        return reviewDecision == "APPROVED" && !isDraft ? .success : .waiting
    }
    public var reviewLabel: String {
        if isDraft { return "Draft" }
        switch reviewDecision {
        case "APPROVED": return "Approved · awaiting merge"
        case "CHANGES_REQUESTED": return "Changes requested"
        default: return "Awaiting review"
        }
    }
}

public struct StackRun: Codable, Identifiable, Equatable, Sendable {
    public var id: String { "\(stackID)/\(runID)" }
    public var stackID: String
    public var stackName: String
    public var runID: String
    public var state: String
    public var signal: Signal
    public var url: URL
    public var pullRequestID: String?
    public init(stackID: String, stackName: String, runID: String, state: String, signal: Signal,
                url: URL, pullRequestID: String? = nil) {
        self.stackID = stackID; self.stackName = stackName; self.runID = runID
        self.state = state; self.signal = signal; self.url = url; self.pullRequestID = pullRequestID
    }
}

public struct GitHubSnapshot: Sendable {
    public var login: String
    public var open: [PullRequest]
    public var recentlyClosed: [PullRequest]
    public var ignoredDraftIDs: Set<String>
    public init(login: String, open: [PullRequest], recentlyClosed: [PullRequest] = [], ignoredDraftIDs: Set<String> = []) {
        self.login = login; self.open = open; self.recentlyClosed = recentlyClosed
        self.ignoredDraftIDs = ignoredDraftIDs
    }
}

public enum MonitorSummary {
    public static func signal(prs: [PullRequest], runs: [StackRun], hasError: Bool) -> Signal {
        let signals = prs.map(\.signal) + runs.map(\.signal)
        if signals.contains(.failure) { return .failure }
        if hasError || signals.contains(where: { [.waiting, .running, .unknown].contains($0) }) { return .waiting }
        return signals.isEmpty ? .idle : .success
    }
    // IDs and states only: ordering and timestamps must not trigger sounds.
    public static func fingerprint(prs: [PullRequest], runs: [StackRun]) -> String {
        let prStates = prs.map { pr in
            pr.id + ":" + pr.reviewDecision + ":" + String(pr.isDraft) + ":" +
            pr.checks.map { $0.id + ":" + $0.signal.rawValue + ":" + $0.detail }.sorted().joined(separator: ",")
        }
        return (prStates + runs.map { $0.id + ":" + $0.state }).sorted().joined(separator: "|")
    }
}

public enum APIError: LocalizedError {
    case message(String)
    case http(statusCode: Int, retryAfter: Date?, rateLimitReset: Date?)
    case github(GitHubAPIError)

    public var errorDescription: String? {
        switch self {
        case let .message(text): return text
        case let .http(status, _, _):
            let hint = status == 403 || status == 429 ? " Check access permissions or API rate limits." : ""
            return "API returned HTTP \(status).\(hint)"
        case let .github(error): return error.errorDescription
        }
    }
}

public struct GitHubAPIError: LocalizedError, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case transient, rateLimited, permissionDenied, other }
    public let statusCode: Int
    public let kind: Kind
    public let retryAfter: Date?
    public let rateLimitReset: Date?
    public let rateLimitRemaining: Int?

    public init(statusCode: Int, kind: Kind, retryAfter: Date? = nil,
                rateLimitReset: Date? = nil, rateLimitRemaining: Int? = nil) {
        self.statusCode = statusCode
        self.kind = kind
        self.retryAfter = retryAfter
        self.rateLimitReset = rateLimitReset
        self.rateLimitRemaining = rateLimitRemaining
    }

    public var errorDescription: String? {
        let status = "GitHub API returned HTTP \(statusCode)."
        switch kind {
        case .transient: return "\(status) GitHub is temporarily unavailable; a later check is scheduled."
        case .rateLimited: return "\(status) GitHub API rate limit reached; a later check is scheduled."
        case .permissionDenied: return "\(status) Resource not accessible. Check your GitHub token and repository permissions."
        case .other: return "\(status) GitHub could not complete the request. Check account access and try again later."
        }
    }
}

public enum GraphQL {
    public static func request(endpoint: URL, token: String?, query: String,
                               variables: [String: Any] = [:], session: URLSession = .shared) async throws -> [String: Any] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("PRMonitor", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.message("Invalid API response.") }
        let now = Date()
        let retryAfter = parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: now)
        let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset")
            .flatMap(TimeInterval.init).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        let isGitHub = endpoint.host?.lowercased() == "api.github.com"
        // Inspect only structured fields for classification, never include the response body in GitHub errors.
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let errors = object?["errors"] as? [[String: Any]] ?? []
        if isGitHub, !(200..<300).contains(http.statusCode) || !errors.isEmpty {
            let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init)
            let messages = (errors.compactMap { $0["message"] as? String } + [object?["message"] as? String].compactMap { $0 })
                .map { $0.lowercased() }
            let types = errors.compactMap { error in
                (error["type"] as? String) ?? ((error["extensions"] as? [String: Any])?["code"] as? String)
            }.map { $0.uppercased() }
            let kind: GitHubAPIError.Kind
            if [502, 503, 504].contains(http.statusCode) {
                kind = .transient
            } else if http.statusCode == 429 || remaining == 0
                        || (http.statusCode == 403 && retryAfter != nil)
                        || types.contains(where: { ["RATE_LIMITED", "RATE_LIMIT_EXCEEDED"].contains($0) })
                        || messages.contains(where: {
                            $0.contains("rate limit") || $0.contains("rate_limit") || $0.contains("abuse detection")
                                || $0.contains("secondary limit") || $0.contains("submitted too quickly")
                        }) {
                kind = .rateLimited
            } else if http.statusCode == 403 || types.contains("FORBIDDEN")
                        || messages.contains(where: { $0.contains("resource not accessible") }) {
                kind = .permissionDenied
            } else {
                kind = .other
            }
            throw APIError.github(GitHubAPIError(statusCode: http.statusCode, kind: kind, retryAfter: retryAfter,
                                               rateLimitReset: reset, rateLimitRemaining: remaining))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(statusCode: http.statusCode, retryAfter: retryAfter, rateLimitReset: reset)
        }
        guard let object else { throw APIError.message("Invalid GraphQL response.") }
        if !errors.isEmpty {
            throw APIError.message(errors.compactMap { $0["message"] as? String }.joined(separator: "; "))
        }
        guard let result = object["data"] as? [String: Any] else { throw APIError.message("GraphQL response has no data.") }
        return result
    }

    static func parseRetryAfter(_ value: String?, now: Date) -> Date? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(text), seconds.isFinite, seconds >= 0 {
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}
