import Foundation

public struct GitHubClient {
    private let token: String
    private let session: URLSession
    private static let endpoint = URL(string: "https://api.github.com/graphql")!

    public init(token: String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    public func fetch(repositories: [String], includeRecentlyClosed: Bool) async throws -> GitHubSnapshot {
        let scopes = try repositoryScopes(repositories)
        let viewer: ViewerResponse = try await request("query BeaconViewer { viewer { login } }")
        let login = viewer.viewer.login
        let open = try await search(login: login, scopes: scopes, state: "is:open", includeReviews: true)
        var closed: [PullRequest] = []
        var ignoredDraftIDs = open.ignoredDraftIDs
        if includeRecentlyClosed {
            let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-30 * 24 * 60 * 60))
            let result = try await search(login: login, scopes: scopes, state: "is:closed closed:>=\(cutoff)", includeReviews: false)
            closed = result.prs
            ignoredDraftIDs.formUnion(result.ignoredDraftIDs)
        }
        return GitHubSnapshot(login: login, open: open.prs, recentlyClosed: closed, ignoredDraftIDs: ignoredDraftIDs)
    }

    private func repositoryScopes(_ repositories: [String]) throws -> [String] {
        var seen = Set<String>()
        var scopes: [String] = []
        for input in repositories {
            let repository = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
            let ownerCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
            let repositoryCharacters = ownerCharacters.union(CharacterSet(charactersIn: "._"))
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                  parts[0].unicodeScalars.allSatisfy({ ownerCharacters.contains($0) }),
                  parts[1].unicodeScalars.allSatisfy({ repositoryCharacters.contains($0) }),
                  parts[1] != ".", parts[1] != ".." else {
                throw APIError.message("GitHub repositories must use owner/repository format.")
            }
            if seen.insert(repository.lowercased()).inserted { scopes.append("repo:\(repository)") }
        }
        // Separate searches avoid query-length limits and ambiguous combinations of repo qualifiers.
        return scopes.isEmpty ? [""] : scopes
    }

    private func search(login: String, scopes: [String], state: String, includeReviews: Bool) async throws -> (prs: [PullRequest], ignoredDraftIDs: Set<String>) {
        var result: [PullRequest] = []
        var seenPRs = Set<String>()
        var ignoredDraftIDs = Set<String>()
        for scope in scopes {
            let query = "is:pr author:\(login) \(state) \(scope) sort:created-asc"
            var cursor: String?
            var cursors = Set<String>()
            var received = 0
            repeat {
                try Task.checkCancellation()
                let response: SearchResponse = try await request(Self.searchQuery, variables: [
                    "query": query, "after": cursor as Any? ?? NSNull(), "includeReviews": includeReviews
                ])
                let page = response.search
                // Search cannot expose results beyond 1,000, even when pageInfo says otherwise.
                guard page.issueCount <= 1_000 else { throw Self.searchLimitError }
                received += page.nodes.count
                guard received <= 1_000 else { throw Self.searchLimitError }
                for node in page.nodes {
                    guard let node else { throw Self.incompleteResponse }
                    let id = "\(node.repository.nameWithOwner)#\(node.number)"
                    if node.isDraft {
                        ignoredDraftIDs.insert(id)
                        continue
                    }
                    if seenPRs.insert(id.lowercased()).inserted {
                        result.append(try await pullRequest(node))
                    }
                }
                if page.pageInfo.hasNextPage && received >= 1_000 { throw Self.searchLimitError }
                cursor = try page.pageInfo.nextCursor(seen: &cursors)
            } while cursor != nil
        }
        return (result.sorted { $0.id.lowercased() < $1.id.lowercased() }, ignoredDraftIDs)
    }

    private func pullRequest(_ node: PRNode) async throws -> PullRequest {
        guard node.commits.nodes.count == 1, let latest = node.commits.nodes[0],
              latest.commit.oid == node.headRefOid else {
            throw APIError.message("GitHub pull request head changed or is unavailable. Refresh to try again.")
        }
        var checks: [Check] = []
        if let rollup = latest.commit.statusCheckRollup {
            var page = rollup.contexts
            var cursors = Set<String>()
            while true {
                for context in page.nodes {
                    guard let context else { throw Self.incompleteResponse }
                    checks.append(try context.check())
                }
                guard let cursor = try page.pageInfo.nextCursor(seen: &cursors) else { break }
                let response: CommitResponse = try await request(Self.checksQuery, variables: [
                    "id": latest.commit.id, "after": cursor
                ])
                guard let commit = response.node, commit.oid == node.headRefOid,
                      let next = commit.statusCheckRollup else { throw Self.incompleteResponse }
                page = next.contexts
            }
        }
        let reviews = try await reviewSummary(node)
        return PullRequest(repository: node.repository.nameWithOwner, number: node.number, title: node.title,
                           url: node.url, headSHA: node.headRefOid, branch: node.headRefName,
                           state: node.state, reviewDecision: reviews.decision, isDraft: node.isDraft,
                           checks: checks, approvals: reviews.approvals)
    }

    private func reviewSummary(_ node: PRNode) async throws -> (decision: String, approvals: [PullRequestApproval]) {
        // Closed PRs are fetched only to correlate post-merge Spacelift runs.
        guard node.state == "OPEN" else { return (node.reviewDecision ?? "", []) }
        guard var page = node.latestOpinionatedReviews else { throw Self.incompleteResponse }
        var cursors = Set<String>()
        var approved = false
        var changesRequested = false
        var approvals: [PullRequestApproval] = []
        while true {
            // GitHub selects the latest opinion per reviewer, so a dismissed or superseded
            // approval cannot resurrect an older approval. Comments are not new opinions.
            for review in page.nodes {
                guard let review else { throw Self.incompleteResponse }
                guard let author = review.author, review.submittedAt != nil else { continue }
                if node.reviewDecision == nil {
                    if review.state == "CHANGES_REQUESTED" { changesRequested = true }
                    if review.state == "APPROVED", review.commit?.oid == node.headRefOid { approved = true }
                }
                guard review.state == "APPROVED", !author.login.isEmpty,
                      let commitSHA = review.commit?.oid, !commitSHA.isEmpty,
                      let avatarURL = author.avatarUrl.flatMap(Self.reviewURL),
                      let profileURL = author.url.flatMap(Self.reviewURL) else { continue }
                approvals.append(PullRequestApproval(login: author.login, avatarURL: avatarURL,
                                                     profileURL: profileURL, commitSHA: commitSHA))
            }
            guard let cursor = try page.pageInfo.nextCursor(seen: &cursors) else { break }
            let response: ReviewsResponse = try await request(Self.reviewsQuery, variables: [
                "id": node.id, "after": cursor
            ])
            guard let pr = response.node, pr.headRefOid == node.headRefOid,
                  let next = pr.latestOpinionatedReviews else { throw Self.incompleteResponse }
            page = next
        }
        let fallback = changesRequested ? "CHANGES_REQUESTED" : approved ? "APPROVED" : ""
        return (node.reviewDecision ?? fallback, approvals)
    }

    private static func reviewURL(_ value: String) -> URL? {
        guard let url = URL(string: value), let scheme = url.scheme,
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private func request<T: Decodable>(_ query: String, variables: [String: Any] = [:]) async throws -> T {
        try Task.checkCancellation()
        let data = try await GraphQL.request(endpoint: Self.endpoint, token: token, query: query,
                                             variables: variables, session: session)
        do {
            return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: data))
        } catch {
            throw Self.incompleteResponse
        }
    }

    private static var incompleteResponse: APIError {
        .message("GitHub returned incomplete pull request data. Refresh to try again.")
    }
    private static var searchLimitError: APIError {
        .message("GitHub search is limited to 1,000 pull requests. Narrow the repository filters; no partial results were returned.")
    }

    private static let contextFields = """
    __typename
    ... on CheckRun { id name status conclusion detailsUrl }
    ... on StatusContext { id context state targetUrl }
    """
    private static let reviewFields = """
    state submittedAt author { login avatarUrl url } commit { oid }
    """
    private static let searchQuery = """
    query BeaconPullRequests($query: String!, $after: String, $includeReviews: Boolean!) {
      search(query: $query, type: ISSUE, first: 20, after: $after) {
        issueCount pageInfo { hasNextPage endCursor }
        nodes { ... on PullRequest {
          id number title url headRefOid headRefName state reviewDecision isDraft
          repository { nameWithOwner }
          latestOpinionatedReviews(first: 20) @include(if: $includeReviews) {
            pageInfo { hasNextPage endCursor }
            nodes { \(reviewFields) }
          }
          commits(last: 1) { nodes { commit {
            id oid statusCheckRollup { contexts(first: 20) {
              pageInfo { hasNextPage endCursor }
              nodes { \(contextFields) }
            } }
          } } }
        } }
      }
    }
    """
    private static let checksQuery = """
    query BeaconCheckContexts($id: ID!, $after: String!) {
      node(id: $id) { ... on Commit {
        id oid statusCheckRollup { contexts(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes { \(contextFields) }
        } }
      } }
    }
    """
    private static let reviewsQuery = """
    query BeaconReviewOpinions($id: ID!, $after: String) {
      node(id: $id) { ... on PullRequest {
        headRefOid latestOpinionatedReviews(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes { \(reviewFields) }
        }
      } }
    }
    """

    private struct ViewerResponse: Decodable {
        let viewer: Viewer
        struct Viewer: Decodable { let login: String }
    }
    private struct SearchResponse: Decodable { let search: SearchPage }
    private struct SearchPage: Decodable {
        let issueCount: Int
        let nodes: [PRNode?]
        let pageInfo: PageInfo
    }
    private struct PageInfo: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
        func nextCursor(seen: inout Set<String>) throws -> String? {
            guard hasNextPage else { return nil }
            guard let endCursor, !endCursor.isEmpty, seen.insert(endCursor).inserted else {
                throw APIError.message("GitHub pagination did not advance; no partial results were returned.")
            }
            return endCursor
        }
    }
    private struct PRNode: Decodable {
        let id: String
        let number: Int
        let title: String
        let url: URL
        let headRefOid: String
        let headRefName: String
        let state: String
        let reviewDecision: String?
        let latestOpinionatedReviews: ReviewPage?
        let isDraft: Bool
        let repository: Repository
        let commits: Commits
        struct Repository: Decodable { let nameWithOwner: String }
        struct Commits: Decodable {
            let nodes: [Entry?]
            struct Entry: Decodable { let commit: Commit }
        }
    }
    private struct CommitResponse: Decodable { let node: Commit? }
    private struct Commit: Decodable {
        let id: String
        let oid: String
        let statusCheckRollup: Rollup?
    }
    private struct Rollup: Decodable { let contexts: ContextPage }
    private struct ContextPage: Decodable {
        let nodes: [Context?]
        let pageInfo: PageInfo
    }
    private struct Context: Decodable {
        let __typename: String
        let id: String
        let name: String?
        let status: String?
        let conclusion: String?
        let detailsUrl: URL?
        let context: String?
        let state: String?
        let targetUrl: URL?

        func check() throws -> Check {
            switch __typename {
            case "CheckRun":
                guard let name, let status else { throw GitHubClient.incompleteResponse }
                let signal: Signal
                if status != "COMPLETED" {
                    switch status {
                    case "IN_PROGRESS": signal = .running
                    case "PENDING", "QUEUED", "REQUESTED", "WAITING": signal = .waiting
                    default: signal = .unknown
                    }
                } else {
                    switch conclusion {
                    case "SUCCESS", "NEUTRAL", "SKIPPED": signal = .success
                    case "FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "CANCELLED", "STARTUP_FAILURE", "STALE": signal = .failure
                    default: signal = .unknown
                    }
                }
                return Check(id: id, name: name, signal: signal,
                             detail: status == "COMPLETED" ? (conclusion ?? status) : status, url: detailsUrl)
            case "StatusContext":
                guard let context, let state else { throw GitHubClient.incompleteResponse }
                let signal: Signal
                switch state {
                case "SUCCESS": signal = .success
                case "ERROR", "FAILURE": signal = .failure
                case "PENDING", "EXPECTED": signal = .waiting
                default: signal = .unknown
                }
                return Check(id: id, name: context, signal: signal, detail: state, url: targetUrl)
            default:
                throw GitHubClient.incompleteResponse
            }
        }
    }
    private struct ReviewsResponse: Decodable {
        let node: ReviewPR?
        struct ReviewPR: Decodable {
            let headRefOid: String
            let latestOpinionatedReviews: ReviewPage?
        }
    }
    private struct ReviewPage: Decodable {
        let nodes: [Review?]
        let pageInfo: PageInfo
    }
    private struct Review: Decodable {
        let state: String
        let submittedAt: String?
        let author: Author?
        let commit: ReviewCommit?
        struct Author: Decodable {
            let login: String
            let avatarUrl: String?
            let url: String?
        }
        struct ReviewCommit: Decodable { let oid: String? }
    }
}
