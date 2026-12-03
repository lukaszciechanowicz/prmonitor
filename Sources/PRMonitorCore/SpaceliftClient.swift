import Foundation

/// Observes linked stacks, not a human-specific approval inbox. API-key permissions and
/// approval policies do not identify which human, if any, must approve a run.
public struct SpaceliftClient {
    private let endpoint: URL
    private let keyID: String
    private let keySecret: String
    private let bearerToken: String?
    private let session: URLSession

    public init(endpoint: URL, keyID: String, keySecret: String, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.keyID = keyID
        self.keySecret = keySecret
        self.bearerToken = nil
        self.session = session
    }

    public init(endpoint: URL, bearerToken: String, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.keyID = ""
        self.keySecret = ""
        self.bearerToken = bearerToken
        self.session = session
    }

    public func fetch(pullRequests: [PullRequest], trackedStackIDs: Set<String>) async throws -> [StackRun] {
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.path == "/graphql",
              endpoint.query == nil, endpoint.fragment == nil else {
            throw APIError.message("Spacelift requires an HTTPS account endpoint ending in /graphql, without credentials, query, or fragment.")
        }
        guard !pullRequests.isEmpty || !trackedStackIDs.isEmpty else { return [] }
        let token: String
        if let bearerToken {
            guard !bearerToken.isEmpty else {
                throw APIError.message("Spacelift browser session is missing. Sign in again.")
            }
            token = bearerToken
        } else {
            let auth = try await request(query: Self.authenticationQuery, variables: ["id": keyID, "secret": keySecret])
            guard let user = auth["apiKeyUser"] as? [String: Any],
                  let jwt = user["jwt"] as? String, !jwt.isEmpty else {
                throw APIError.message("Spacelift authentication returned no token.")
            }
            token = jwt
        }

        let links = checkLinks(pullRequests)
        var stacks: [Stack] = []
        if !pullRequests.isEmpty {
            stacks = try await discoverStacks(token: token)
        }
        // Direct lookup also detects revoked access/deleted stacks instead of silently
        // treating an incomplete account search as a successful empty result.
        let discoveredIDs = Set(stacks.map(\.id))
        for id in trackedStackIDs.union(links.keys).subtracting(discoveredIDs).sorted() {
            let data = try await request(token: token, query: Self.stackQuery, variables: ["id": id])
            guard let object = data["stack"] as? [String: Any] else {
                throw APIError.message("A monitored Spacelift stack is unavailable. Check stack access or clear its saved association.")
            }
            stacks.append(try Stack(object))
        }

        var result: [StackRun] = []
        for stack in stacks {
            let linkedPRs = links[stack.id] ?? []
            let repositoryPRs = pullRequests.filter { stack.matchesRepository($0.repository) }
            guard trackedStackIDs.contains(stack.id) || !linkedPRs.isEmpty || !repositoryPRs.isEmpty else { continue }
            var associated = trackedStackIDs.contains(stack.id) || !linkedPRs.isEmpty || repositoryPRs.contains {
                !$0.headSHA.isEmpty && $0.headSHA == stack.trackedSHA
            }
            var selected: [String: (Run, String?)] = [:]
            var latestTracked: Run?
            var latestForPR: [String: Run] = [:]

            // Both list fields use the last run ID as a before cursor and an empty
            // page as exhaustion, exactly as spacectl's run_list.go does. No cap.
            for field in ["runs", "proposedRuns"] {
                if field == "proposedRuns" && repositoryPRs.isEmpty && linkedPRs.isEmpty { continue }
                var before: String?
                var cursors = Set<String>()
                while true {
                    try Task.checkCancellation()
                    let query = """
                    query PRMonitorRuns($id: ID!, $before: ID) {
                      stack(id: $id) {
                        \(field)(before: $before) {
                          id state branch createdAt needsApproval commit { hash }
                        }
                      }
                    }
                    """
                    let data = try await request(token: token, query: query,
                                                 variables: ["id": stack.id, "before": before.map { $0 as Any } ?? NSNull()])
                    guard let object = data["stack"] as? [String: Any],
                          let page = object[field] as? [[String: Any]] else { throw Self.malformedResponse() }
                    if page.isEmpty { break }
                    for object in page {
                        let run = try Run(object)
                        let matchingPR = linkedPRs.first(where: { $0.runID == run.id })?.pr
                            ?? repositoryPRs.first(where: { run.matches($0) })
                        if matchingPR != nil { associated = true }
                        if field == "runs" {
                            if latestTracked == nil || run.createdAt > latestTracked!.createdAt { latestTracked = run }
                            if !run.isTerminal { selected[run.id] = (run, matchingPR?.id) }
                        } else if let pr = matchingPR {
                            if pr.state.uppercased() == "OPEN",
                               latestForPR[pr.id] == nil || run.createdAt > latestForPR[pr.id]!.createdAt {
                                latestForPR[pr.id] = run
                            }
                            if !run.isTerminal { selected[run.id] = (run, pr.id) }
                        }
                    }
                    guard let cursor = page.last?["id"] as? String,
                          !cursor.isEmpty, cursors.insert(cursor).inserted else {
                        throw APIError.message("Spacelift run pagination did not advance; results are incomplete.")
                    }
                    before = cursor
                }
            }
            guard associated else { continue }
            if let run = latestTracked {
                let prID = selected[run.id]?.1 ?? linkedPRs.first(where: { $0.runID == run.id })?.pr.id
                    ?? repositoryPRs.first(where: { run.matches($0) })?.id
                selected[run.id] = (run, prID)
            }
            for (prID, run) in latestForPR { selected[run.id] = (run, prID) }
            for (run, prID) in selected.values {
                let url = endpoint.deletingLastPathComponent().appendingPathComponent("stack")
                    .appendingPathComponent(stack.id).appendingPathComponent("run").appendingPathComponent(run.id)
                result.append(StackRun(stackID: stack.id, stackName: stack.name, runID: run.id,
                                       state: run.state, signal: run.signal, url: url, pullRequestID: prID))
            }
        }
        return result.sorted { $0.id < $1.id }
    }

    private func request(token: String? = nil, query: String, variables: [String: Any]) async throws -> [String: Any] {
        do {
            return try await GraphQL.request(endpoint: endpoint, token: token, query: query,
                                             variables: variables, session: session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Never propagate credentials even if an upstream error happens to echo input.
            var message = error.localizedDescription
            if bearerToken != nil {
                message += " Check account permissions; if your browser session has expired, sign in again."
            }
            for secret in [keySecret, bearerToken ?? "", token ?? ""] where !secret.isEmpty {
                message = message.replacingOccurrences(of: secret, with: "[redacted]")
            }
            throw APIError.message(message)
        }
    }

    private func discoverStacks(token: String) async throws -> [Stack] {
        var result: [Stack] = []
        var after: String?
        var cursors = Set<String>()
        var ids = Set<String>()
        while true {
            try Task.checkCancellation()
            var input: [String: Any] = ["first": 50]
            if let after { input["after"] = after }
            let data = try await request(token: token, query: Self.searchQuery, variables: ["input": input])
            guard let search = data["searchStacks"] as? [String: Any],
                  let edges = search["edges"] as? [[String: Any]],
                  let info = search["pageInfo"] as? [String: Any],
                  let hasNext = info["hasNextPage"] as? Bool else { throw Self.malformedResponse() }
            for edge in edges {
                guard let object = edge["node"] as? [String: Any] else { throw Self.malformedResponse() }
                let stack = try Stack(object)
                if ids.insert(stack.id).inserted { result.append(stack) }
            }
            guard hasNext else { return result }
            guard !edges.isEmpty, let cursor = info["endCursor"] as? String,
                  !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw APIError.message("Spacelift stack pagination did not advance; results are incomplete.")
            }
            after = cursor
        }
    }

    private struct CheckLink {
        let pr: PullRequest
        let runID: String?
    }

    private func checkLinks(_ prs: [PullRequest]) -> [String: [CheckLink]] {
        var result: [String: [CheckLink]] = [:]
        for pr in prs {
            for check in pr.checks {
                guard let url = check.url, url.scheme?.lowercased() == "https",
                      url.host?.lowercased() == endpoint.host?.lowercased(),
                      url.port == endpoint.port, url.user == nil, url.password == nil else { continue }
                let parts = url.pathComponents.filter { $0 != "/" }
                guard parts.count >= 2, parts[0] == "stack", !parts[1].isEmpty else { continue }
                let runID = parts.count >= 4 && parts[2] == "run" ? parts[3] : nil
                result[parts[1], default: []].append(CheckLink(pr: pr, runID: runID))
            }
        }
        return result
    }

    private struct Stack {
        let id: String
        let name: String
        let repository: String
        let namespace: String
        let trackedSHA: String?

        init(_ object: [String: Any]) throws {
            id = try SpaceliftClient.string("id", in: object)
            name = try SpaceliftClient.string("name", in: object)
            repository = try SpaceliftClient.string("repository", in: object, allowEmpty: true)
            namespace = try SpaceliftClient.string("namespace", in: object, allowEmpty: true)
            trackedSHA = (object["trackedCommit"] as? [String: Any])?["hash"] as? String
        }

        func matchesRepository(_ fullName: String) -> Bool {
            // VCS namespace is necessary: repository basename alone links unrelated orgs.
            let fullRepository = repository.contains("/") ? repository : "\(namespace)/\(repository)"
            return fullRepository.lowercased() == fullName.lowercased()
        }
    }

    private struct Run {
        let id: String
        let state: String
        let branch: String
        let sha: String?
        let createdAt: Double
        let needsApproval: Bool

        init(_ object: [String: Any]) throws {
            id = try SpaceliftClient.string("id", in: object)
            state = try SpaceliftClient.string("state", in: object)
            branch = try SpaceliftClient.string("branch", in: object, allowEmpty: true)
            sha = (object["commit"] as? [String: Any])?["hash"] as? String
            guard let created = object["createdAt"] as? NSNumber,
                  let approval = object["needsApproval"] as? Bool else { throw SpaceliftClient.malformedResponse() }
            createdAt = created.doubleValue
            needsApproval = approval
        }

        func matches(_ pr: PullRequest) -> Bool {
            if let sha, !sha.isEmpty, !pr.headSHA.isEmpty { return sha == pr.headSHA }
            return !branch.isEmpty && branch == pr.branch
        }

        var isTerminal: Bool {
            ["FINISHED", "FAILED", "CANCELED", "DISCARDED", "STOPPED", "SKIPPED"].contains(state)
        }

        var signal: Signal {
            switch state {
            case "FINISHED": return .success
            case "FAILED": return .failure
            case "CANCELED", "DISCARDED", "STOPPED", "SKIPPED": return .idle
            default:
                if needsApproval { return .waiting }
                switch state {
                case "UNCONFIRMED", "PENDING_REVIEW", "QUEUED", "READY", "PENDING": return .waiting
                case "PREPARING", "INITIALIZING", "PLANNING", "CONFIRMED", "APPLYING", "PERFORMING",
                     "DESTROYING", "PREPARING_APPLY", "PREPARING_REPLAN", "REPLAN_REQUESTED": return .running
                default: return .unknown
                }
            }
        }
    }

    private static func string(_ key: String, in object: [String: Any], allowEmpty: Bool = false) throws -> String {
        guard let value = object[key] as? String, allowEmpty || !value.isEmpty else { throw malformedResponse() }
        return value
    }

    private static func malformedResponse() -> APIError {
        .message("Spacelift returned an incomplete or invalid response.")
    }

    // Schema sources:
    // https://github.com/spacelift-io/spacelift-api-bruno/blob/main/Spacelift/Stacks/Search%20Stacks.bru
    // https://github.com/spacelift-io/spacectl/blob/main/internal/cmd/stack/list.go
    // https://github.com/spacelift-io/spacectl/blob/main/internal/cmd/stack/run_list.go
    // https://docs.spacelift.io/concepts/run#full-list-of-potential-run-states
    private static let authenticationQuery = """
    mutation PRMonitorToken($id: ID!, $secret: String!) {
      apiKeyUser(id: $id, secret: $secret) { jwt }
    }
    """
    private static let stackFields = "id name repository namespace trackedCommit { hash }"
    private static let stackQuery = "query PRMonitorStack($id: ID!) { stack(id: $id) { \(stackFields) } }"
    private static let searchQuery = """
    query PRMonitorStacks($input: SearchInput!) {
      searchStacks(input: $input) {
        edges { node { \(stackFields) } }
        pageInfo { hasNextPage endCursor }
      }
    }
    """
}
