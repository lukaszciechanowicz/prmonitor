import Foundation
import Testing
@testable import PRMonitorCore

@Suite final class SpaceliftClientTests {
    @Test func testClosedPRRetainsOutstandingReviewButNotHistoricalProposedFailure() async throws { for state in ["MERGED", "CLOSED"] {
        let fixture = SpaceliftFixture()
        var pr = pullRequest()
        pr.state = state
        fixture.tracked = [[run("deployment", "FINISHED", sha: "merge-sha", branch: "main", time: 30)]]
        fixture.proposed = [[run("review", "PENDING_REVIEW", time: 20)],
                            [run("failed-preview", "FAILED", time: 10)]]
        let result = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
        #expect(Set(result.map(\.runID)) == ["deployment", "review"])
        #expect(result.first(where: { $0.runID == "review" })?.signal == .waiting)
        #expect(!(result.contains(where: { $0.signal == .failure })))
    }
         }

    @Test func testRunStatesAndApprovalRequirements() async throws { let expectations: [(String, Bool, Signal)] = [
        ("FAILED", false, .failure), ("UNCONFIRMED", false, .waiting),
        ("PENDING_REVIEW", false, .waiting), ("PLANNING", true, .waiting),
        ("QUEUED", true, .waiting), ("QUEUED", false, .waiting),
        ("APPLYING", false, .running), ("PREPARING_REPLAN", false, .running),
        ("CONFIRMED", false, .running), ("FINISHED", false, .success),
        ("DISCARDED", false, .idle), ("STOPPED", false, .idle),
        ("CANCELED", false, .idle), ("SKIPPED", false, .idle),
        ("NEW_SERVER_STATE", false, .unknown)
    ]
    for (state, approval, signal) in expectations {
        let fixture = SpaceliftFixture()
        fixture.tracked = [[run("r1", state, approval: approval)]]
        let result = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
        #expect(result.map(\.signal) == [signal], "State: \(state)")
        #expect(result.map(\.state) == [state])
    }
         }

    @Test func testAssociationSurvivesSuccessfulPreviewMergeAndNextDeployment() async throws { let fixture = SpaceliftFixture()
    fixture.proposed = [[run("preview", "FINISHED", sha: "pr-head")]]
    let pr = pullRequest(sha: "pr-head")
    let preview = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
    #expect(preview.map(\.runID) == ["preview"])
    #expect(preview.first?.signal == .success)
    #expect(preview.first?.pullRequestID == pr.id)
    let persisted = Set(preview.map(\.stackID))
    
    fixture.tracked = [[run("merge", "UNCONFIRMED", sha: "merge-sha", branch: "main")]]
    let merged = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: persisted)
    #expect(merged.map(\.runID) == ["merge"])
    #expect(merged.first?.signal == .waiting)
    #expect(merged.first?.pullRequestID == nil)
    
    fixture.tracked = [[run("next", "QUEUED", sha: "next-merge", branch: "main", approval: true)]]
    let next = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: persisted)
    #expect(next.map(\.runID) == ["next"])
    #expect(next.first?.signal == .waiting)
    
    fixture.tracked = [[run("next", "FINISHED", sha: "next-merge", branch: "main")]]
    let finished = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: persisted)
    #expect(finished.map(\.stackID) == ["infra"])
    #expect(finished.first?.signal == .success)
         }

    @Test func testRecentMergedPRCheckDiscoversDeploymentWithDifferentSHA() async throws { let fixture = SpaceliftFixture()
    var pr = pullRequest(sha: "original-head")
    pr.state = "MERGED"
    pr.checks = [Check(id: "c", name: "Spacelift", signal: .success,
                       url: fixture.webURL("stack/infra/run/preview"))]
    fixture.stack = makeStack(repository: "another-repo", namespace: "another-org")
    fixture.tracked = [[run("deployment", "UNCONFIRMED", sha: "squash-merge", branch: "main")]]
    fixture.proposed = [[run("preview", "FAILED", sha: "original-head")]]
    let result = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
    #expect(result.map(\.runID) == ["deployment"])
    #expect(result.first?.signal == .waiting)
         }

    @Test func testChecksMatchExactAccountAndCarryPRLinkWithoutCommitMatch() async throws { let fixture = SpaceliftFixture()
    fixture.stack = makeStack(repository: "different", namespace: "elsewhere")
    var pr = pullRequest()
    pr.checks = [Check(id: "c", name: "Infrastructure", signal: .waiting,
                       url: fixture.webURL("stack/infra/run/check-run"))]
    fixture.proposed = [[run("check-run", "PENDING_REVIEW", sha: "different-commit")]]
    let result = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
    #expect(result.map(\.runID) == ["check-run"])
    #expect(result.first?.pullRequestID == pr.id)
    #expect(result.first?.url == fixture.webURL("stack/infra/run/check-run"))
    
    pr.checks[0].url = URL(string: "https://\(fixture.endpoint.host!).attacker.example/stack/infra/run/check-run")!
    let unrelated = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
    #expect(unrelated.isEmpty)
         }

    @Test func testRepositoryNamespaceAndSHAAvoidUnrelatedStacksAndStaleBranches() async throws { let fixture = SpaceliftFixture()
    fixture.stackPages = [[makeStack(repository: "repo", namespace: "other-org")]]
    fixture.rejectRunRequests = true
    let unrelated = try await fixture.client.fetch(pullRequests: [pullRequest()], trackedStackIDs: [])
    #expect(unrelated.isEmpty)
    
    fixture.rejectRunRequests = false
    fixture.stackPages = [[makeStack()]]
    fixture.proposed = [[run("old", "FAILED", sha: "old-head", branch: "feature")]]
    let stale = try await fixture.client.fetch(pullRequests: [pullRequest(sha: "new-head")], trackedStackIDs: [])
    #expect(stale.isEmpty)
         }

    @Test func testBranchFallbackLinksRunWithoutCommitHash() async throws { let fixture = SpaceliftFixture()
    fixture.proposed = [[run("preview", "PLANNING", sha: "", branch: "feature")]]
    let pr = pullRequest()
    let result = try await fixture.client.fetch(pullRequests: [pr], trackedStackIDs: [])
    #expect(result.first?.pullRequestID == pr.id)
    #expect(result.first?.signal == .running)
         }

    @Test func testExhaustsStackAndRunPagesAndRetainsOlderOutstandingDeployment() async throws { let fixture = SpaceliftFixture()
    fixture.stackPages = [[makeStack(id: "unrelated", repository: "other")], [makeStack()]]
    fixture.tracked = [
        [run("latest", "FINISHED", sha: "main", time: 30)],
        [run("waiting", "UNCONFIRMED", sha: "older-main", time: 20)],
        [run("historic-failure", "FAILED", time: 10)]
    ]
    fixture.proposed = [
        [run("other-pr", "FAILED", sha: "someone-else", time: 40)],
        [run("own-preview", "PLANNING", sha: "head", time: 30)]
    ]
    let result = try await fixture.client.fetch(pullRequests: [pullRequest()], trackedStackIDs: [])
    #expect(Set(result.map(\.runID)) == ["latest", "waiting", "own-preview"])
    #expect(result.first(where: { $0.runID == "waiting" })?.signal == .waiting)
         }

    @Test func testLatestSuccessfulPreviewSupersedesHistoricalFailure() async throws { let fixture = SpaceliftFixture()
    fixture.proposed = [[run("retry", "FINISHED", time: 20)], [run("failed", "FAILED", time: 10)]]
    let result = try await fixture.client.fetch(pullRequests: [pullRequest()], trackedStackIDs: [])
    #expect(result.map(\.runID) == ["retry"])
    #expect(result.first?.signal == .success)
         }

    @Test func testNonAdvancingPaginationFailsInsteadOfReturningPartialResults() async throws { for loopingStacks in [true, false] {
        let fixture = SpaceliftFixture()
        if loopingStacks {
            fixture.loopStackPages = true
        } else {
            fixture.loopRunPages = true
            fixture.tracked = [[run("stuck", "UNCONFIRMED")]]
        }
        do {
            _ = try await fixture.client.fetch(pullRequests: [pullRequest()], trackedStackIDs: ["infra"])
            Issue.record("Incomplete pagination must fail")
        } catch {
            #expect(error.localizedDescription.contains("pagination did not advance"))
        }
    }
         }

    @Test func testMissingTrackedStackIsAnAccessErrorNotSilentSuccess() async throws { let fixture = SpaceliftFixture()
    fixture.missingStack = true
    do {
        _ = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
        Issue.record("Unavailable association must not look healthy")
    } catch {
        #expect(error.localizedDescription.contains("unavailable"))
    }
         }

    @Test func testGraphQLErrorsRedactCredentials() async throws { let fixture = SpaceliftFixture()
    fixture.errorMessage = "Authentication failed for fixture-secret"
    do {
        _ = try await fixture.client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
        Issue.record("GraphQL failure must propagate")
    } catch {
        #expect(!(error.localizedDescription.contains("fixture-secret")))
        #expect(error.localizedDescription.contains("[redacted]"))
    }
         }

    @Test func testRejectsUnsafeEndpointsBeforeAuthentication() async throws { let fixture = SpaceliftFixture()
    for endpoint in ["http://account.app.spacelift.io/graphql", "https://user:password@account.app.spacelift.io/graphql",
                     "https://account.app.spacelift.io/", "https://account.app.spacelift.io/graphql?secret=x",
                     "https://account.app.spacelift.io/graphql#fragment"] {
        let client = SpaceliftClient(endpoint: URL(string: endpoint)!, keyID: "id", keySecret: "secret", session: fixture.session)
        do {
            _ = try await client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
            Issue.record("Unsafe endpoint must not receive credentials")
        } catch {
            #expect(error.localizedDescription.contains("HTTPS account endpoint"))
        }
    }
    #expect(fixture.requestCount == 0)
         }

    @Test func testBearerModeUsesSessionDirectlyWithoutAPIKeyMutation() async throws {
        let fixture = SpaceliftFixture()
        fixture.rejectAuthentication = true
        fixture.expectedBearer = "browser-session"
        fixture.tracked = [[run("deployment", "UNCONFIRMED")]]
        let client = SpaceliftClient(endpoint: fixture.endpoint, bearerToken: "browser-session", session: fixture.session)
        let result = try await client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
        #expect(result.map(\.runID) == ["deployment"])
        #expect(result.first?.signal == .waiting)
    }

    @Test func testBearerDenialRedactsSessionAndRequestsFreshSignIn() async throws {
        let fixture = SpaceliftFixture()
        fixture.rejectAuthentication = true
        fixture.errorMessage = "unauthorized browser-session"
        let client = SpaceliftClient(endpoint: fixture.endpoint, bearerToken: "browser-session", session: fixture.session)
        do {
            _ = try await client.fetch(pullRequests: [], trackedStackIDs: ["infra"])
            Issue.record("Denied session must fail")
        } catch {
            #expect(!error.localizedDescription.contains("browser-session"))
            #expect(error.localizedDescription.contains("[redacted]"))
            #expect(error.localizedDescription.contains("sign in again"))
        }
    }
}

private func pullRequest(sha: String = "head") -> PullRequest {
    PullRequest(repository: "org/repo", number: 7, title: "Infrastructure change",
                url: URL(string: "https://github.com/org/repo/pull/7")!, headSHA: sha, branch: "feature")
}

private func makeStack(id: String = "infra", repository: String = "repo", namespace: String = "org") -> [String: Any] {
    ["id": id, "name": "Infrastructure", "repository": repository, "namespace": namespace,
     "trackedCommit": ["hash": "main-head"]]
}

private func run(_ id: String, _ state: String, sha: String = "head", branch: String = "feature",
                 time: Int = 1, approval: Bool = false) -> [String: Any] {
    ["id": id, "state": state, "commit": ["hash": sha], "branch": branch,
     "createdAt": time, "needsApproval": approval]
}

private final class SpaceliftFixture {
    let endpoint: URL
    let session: URLSession
    var client: SpaceliftClient {
        SpaceliftClient(endpoint: endpoint, keyID: "fixture-id", keySecret: "fixture-secret", session: session)
    }
    var stack: [String: Any] = makeStack()
    var stackPages: [[[String: Any]]]?
    var tracked: [[[String: Any]]] = []
    var proposed: [[[String: Any]]] = []
    var loopStackPages = false
    var loopRunPages = false
    var rejectRunRequests = false
    var missingStack = false
    var errorMessage: String?
    private(set) var requestCount = 0
    var expectedBearer = "fixture-jwt"
    var rejectAuthentication = false

    init() {
        endpoint = URL(string: "https://\(UUID().uuidString.lowercased()).app.spacelift.io/graphql")!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpaceliftURLProtocol.self]
        session = URLSession(configuration: config)
        SpaceliftURLProtocol.register(host: endpoint.host!) { [weak self] request in
            guard let self else { throw APIError.message("Fixture no longer available") }
            return try self.respond(request)
        }
    }

    deinit {
        SpaceliftURLProtocol.unregister(host: endpoint.host!)
        session.invalidateAndCancel()
    }

    func webURL(_ path: String) -> URL { endpoint.deletingLastPathComponent().appendingPathComponent(path) }

    private func respond(_ request: URLRequest) throws -> [String: Any] {
        requestCount += 1
        var bytes = request.httpBody
        if bytes == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 { throw stream.streamError ?? APIError.message("Cannot read request") }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            bytes = data
        }
        let body = try JSONSerialization.jsonObject(with: bytes ?? Data()) as! [String: Any]
        let query = body["query"] as! String
        let variables = body["variables"] as! [String: Any]
        if let errorMessage { return ["errors": [["message": errorMessage]]] }
        if query.contains("apiKeyUser") {
            if rejectAuthentication { throw APIError.message("Bearer mode must not exchange API keys") }
            return ["data": ["apiKeyUser": ["jwt": "fixture-jwt"]]]
        }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(expectedBearer)" else {
            throw APIError.message("Missing exchanged bearer credential")
        }
        if query.contains("searchStacks") {
            let pages = stackPages ?? [[stack]]
            let input = variables["input"] as! [String: Any]
            let page = loopStackPages ? 0 : Int(input["after"] as? String ?? "0")!
            let nodes = page < pages.count ? pages[page] : []
            return ["data": ["searchStacks": ["edges": nodes.map { ["node": $0] },
                     "pageInfo": ["hasNextPage": loopStackPages || page + 1 < pages.count,
                                  "endCursor": loopStackPages ? "same" : String(page + 1)]]]]
        }
        if query.contains("(before:") {
            if rejectRunRequests { throw APIError.message("Unrelated stack history must not be queried") }
            let field = query.contains("proposedRuns(before:") ? "proposedRuns" : "runs"
            let pages = field == "runs" ? tracked : proposed
            let cursor = variables["before"] as? String
            var page = 0
            if let cursor, let index = pages.firstIndex(where: { $0.last?["id"] as? String == cursor }) {
                page = index + 1
            }
            if loopRunPages { page = 0 }
            return ["data": ["stack": [field: page < pages.count ? pages[page] : []]]]
        }
        return ["data": ["stack": missingStack ? NSNull() : stack as Any]]
    }
}


private final class SpaceliftURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest) throws -> [String: Any]] = [:]

    static func register(host: String, handler: @escaping (URLRequest) throws -> [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        handlers[host] = handler
    }

    static func unregister(host: String) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeValue(forKey: host)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handlers[request.url!.host!]
        Self.lock.unlock()
        do {
            guard let handler else { throw APIError.message("No fixture for endpoint") }
            let data = try JSONSerialization.data(withJSONObject: handler(request))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                                                                 httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
