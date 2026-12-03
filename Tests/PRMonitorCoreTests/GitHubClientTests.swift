import Foundation
import Testing
@testable import PRMonitorCore

@Suite final class GitHubClientTests {
    private var cleanups: [() -> Void] = []
    private func finishFixtures() {
        let pending = cleanups
        cleanups.removeAll()
        pending.forEach { $0() }
    }
    @Test func testPaginatesSearchAndMoreThanOneHundredCheckContexts() async throws { defer { finishFixtures() }
            let successful = (0..<120).map { checkRun("check-\($0)", conclusion: "SUCCESS") }
            let (client, _) = makeClient([
                viewer,
                { request in
                    #expect(request.search.contains("author:octocat"))
                    #expect(request.search.contains("is:open"))
                    #expect(request.variables["after"] is NSNull)
                    return self.search([self.pr(1, checks: Array(successful.prefix(20)), nextCheck: "checks-2")],
                                       count: 3, next: "search-2")
                },
                { request in
                    #expect(request.query.contains("BeaconCheckContexts"))
                    #expect(request.variables["id"] as? String == "commit-1")
                    #expect(request.variables["after"] as? String == "checks-2")
                    return ["data": ["node": ["id": "commit-1", "oid": "sha-1", "statusCheckRollup": [
                        "contexts": self.page(Array(successful.dropFirst(20)), next: "checks-3")
                    ]]]]
                },
                { request in
                    #expect(request.variables["after"] as? String == "checks-3")
                    return ["data": ["node": ["id": "commit-1", "oid": "sha-1", "statusCheckRollup": [
                        "contexts": self.page([self.status("legacy-error", state: "ERROR")])
                    ]]]]
                },
                { request in
                    #expect(request.variables["after"] as? String == "search-2")
                    return self.search([self.pr(2, decision: nil, checks: [self.checkRun("draft-failed", conclusion: "FAILURE")],
                                                draft: true, nextCheck: "draft-checks-2")], count: 3, next: "search-3")
                },
                { request in
                    #expect(request.variables["after"] as? String == "search-3")
                    return self.search([self.pr(3)], count: 3)
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.login == "octocat")
            #expect(snapshot.open.map(\.number) == [1, 3])
            #expect(snapshot.ignoredDraftIDs == ["acme/repo#2"])
            #expect(snapshot.open[0].checks.count == 121)
            #expect(snapshot.open[0].checks.last?.signal == .failure)
            #expect(snapshot.open[0].signal == .failure)
            #expect(snapshot.open[1].headSHA == "sha-3")
            #expect(snapshot.open[1].branch == "feature-3")
            #expect(snapshot.open[1].signal == .success)
         }

    @Test func testDraftFailureDoesNotInfluenceSummaryOrFetchDetails() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([
                    self.pr(1, decision: nil, checks: [self.checkRun("draft-failed", conclusion: "FAILURE")],
                            draft: true, nextCheck: "draft-checks-2", nextReview: "draft-reviews-2"),
                    self.pr(2)
                ]) }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open.map(\.number) == [2])
            #expect(snapshot.ignoredDraftIDs == ["acme/repo#1"])
            #expect(MonitorSummary.signal(prs: snapshot.open, runs: [], hasError: false) == .success)
         }

    @Test func testOnlyDraftsPaginatesSearchWithoutChecksOrReviewRequests() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { request in
                    #expect(request.search.contains("is:open"))
                    return self.search([self.pr(1, decision: nil, draft: true, nextCheck: "draft-checks-1")],
                                       count: 2, next: "draft-search-2")
                },
                { request in
                    #expect(request.variables["after"] as? String == "draft-search-2")
                    return self.search([self.pr(2, decision: nil, draft: true, nextCheck: "draft-checks-2")], count: 2)
                },
                { request in
                    #expect(request.search.contains("is:closed"))
                    var draft = self.pr(3, decision: nil, draft: true, nextCheck: "draft-checks-3")
                    draft["state"] = "CLOSED"
                    return self.search([draft])
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: true)
            #expect(snapshot.open.isEmpty)
            #expect(snapshot.recentlyClosed.isEmpty)
            #expect(snapshot.ignoredDraftIDs == ["acme/repo#1", "acme/repo#2", "acme/repo#3"])
            #expect(MonitorSummary.signal(prs: snapshot.open, runs: [], hasError: false) == .idle)
         }

    @Test func testMapsRunningWaitingFailureAndTerminalCheckStates() async throws { defer { finishFixtures() }
            let conclusions: [(String, Signal)] = [
                ("SUCCESS", .success), ("NEUTRAL", .success), ("SKIPPED", .success),
                ("FAILURE", .failure), ("TIMED_OUT", .failure), ("ACTION_REQUIRED", .failure),
                ("CANCELLED", .failure), ("STARTUP_FAILURE", .failure), ("STALE", .failure),
                ("FUTURE_CONCLUSION", .unknown)
            ]
            let statuses: [(String, Signal)] = [
                ("IN_PROGRESS", .running), ("PENDING", .waiting), ("QUEUED", .waiting),
                ("REQUESTED", .waiting), ("WAITING", .waiting), ("FUTURE_STATUS", .unknown)
            ]
            let legacy: [(String, Signal)] = [
                ("SUCCESS", .success), ("FAILURE", .failure), ("ERROR", .failure),
                ("PENDING", .waiting), ("EXPECTED", .waiting), ("FUTURE_STATUS", .unknown)
            ]
            let contexts = conclusions.map { checkRun($0.0, conclusion: $0.0) }
                + statuses.map { checkRun($0.0, status: $0.0) }
                + [checkRun("missing-conclusion")]
                + legacy.map { status("legacy-\($0.0)", state: $0.0) }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, checks: Array(contexts.prefix(20)), nextCheck: "remaining-contexts")]) },
                { request in
                    #expect(request.variables["after"] as? String == "remaining-contexts")
                    return ["data": ["node": ["id": "commit-1", "oid": "sha-1", "statusCheckRollup": [
                        "contexts": self.page(Array(contexts.dropFirst(20)))
                    ]]]]
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open[0].checks.map(\.signal) == conclusions.map(\.1) + statuses.map(\.1) + [.unknown] + legacy.map(\.1))
            #expect(snapshot.open[0].checks[3].detail == "FAILURE")
            #expect(snapshot.open[0].checks[10].detail == "IN_PROGRESS")
            #expect(snapshot.open[0].checks[0].url == URL(string: "https://github.com/acme/repo/actions/runs/1"))
         }

    @Test func testFallbackApprovalsRequireCurrentHeadAndIgnoreDismissedAndPendingReviews() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([
                    self.pr(1, decision: nil, reviews: [self.review("APPROVED", sha: "sha-1")]),
                    self.pr(2, decision: nil, reviews: [self.review("APPROVED", sha: "old-sha")]),
                    self.pr(3, decision: nil, reviews: [self.review("DISMISSED", sha: "sha-3")]),
                    self.pr(4, decision: nil, reviews: [self.review("PENDING", sha: "sha-4", submitted: false)]),
                    self.pr(5, decision: nil, reviews: [self.review("APPROVED", sha: "sha-5", author: false)])
                ]) }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open.map(\.reviewDecision) == ["APPROVED", "", "", "", ""])
            #expect(snapshot.open.map(\.signal) == [.success, .waiting, .waiting, .waiting, .waiting])
            #expect(snapshot.open.map { $0.approvals.map(\.commitSHA) } == [["sha-1"], ["old-sha"], [], [], []])
         }

    @Test func testReviewFallbackPaginatesAndChangesRequestedOverridesApproval() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, decision: nil,
                    reviews: (0..<20).map { self.review("APPROVED", sha: "sha-1", login: "reviewer-\($0)") },
                    nextReview: "reviews-2")]) },
                { request in
                    #expect(request.variables["id"] as? String == "pr-1")
                    #expect(request.variables["after"] as? String == "reviews-2")
                    // A request for changes remains relevant after more commits until resolved.
                    return self.reviews(1, [self.review("CHANGES_REQUESTED", sha: "old-sha")])
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open[0].reviewDecision == "CHANGES_REQUESTED")
            #expect(snapshot.open[0].reviewLabel == "Changes requested")
            #expect(snapshot.open[0].signal == .waiting)
            #expect(snapshot.open[0].approvals.count == 20)
         }

    @Test func testFallbackApprovalCanArriveOnlyOnContinuation() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, decision: nil,
                    reviews: (0..<20).map { self.review("DISMISSED", sha: "sha-1", login: "reviewer-\($0)") },
                    nextReview: "reviews-2")]) },
                { _ in self.reviews(1, [self.review("APPROVED", sha: "sha-1", login: "current-reviewer")]) }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open[0].reviewDecision == "APPROVED")
            #expect(snapshot.open[0].signal == .success)
            #expect(snapshot.open[0].approvals.map(\.login) == ["current-reviewer"])
         }

    @Test func testAuthoritativeReviewDecisionDoesNotUseFallback() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, decision: "REVIEW_REQUIRED"), self.pr(2, decision: "CHANGES_REQUESTED")]) }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open.map(\.reviewDecision) == ["REVIEW_REQUIRED", "CHANGES_REQUESTED"])
         }

    @Test func testInlineApprovalAvatarsPreserveAuthoritativeDecisionWithoutExtraRequests() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { request in
                    #expect(request.variables["includeReviews"] as? Bool == true)
                    return self.search([self.pr(1, decision: "REVIEW_REQUIRED", reviews: [
                        self.review("APPROVED", sha: "sha-1", login: "alice"),
                        self.review("APPROVED", sha: "old-sha", login: "bob"),
                        self.review("DISMISSED", sha: "sha-1", login: "dismissed"),
                        self.review("CHANGES_REQUESTED", sha: "sha-1", login: "requester"),
                        self.review("PENDING", sha: "sha-1", login: "pending"),
                        self.review("APPROVED", sha: "sha-1", submitted: false, login: "unsubmitted"),
                        self.review("APPROVED", sha: "sha-1", author: false),
                        self.review("APPROVED", sha: "sha-1", login: "bad-avatar", avatarURL: "not-an-absolute-url"),
                        self.review("APPROVED", sha: "sha-1", login: "bad-profile", profileURL: "file:///tmp/profile"),
                        self.review("APPROVED", sha: "", login: "missing-commit")
                    ])])
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            let pr = try #require(snapshot.open.first)
            #expect(pr.reviewDecision == "REVIEW_REQUIRED")
            #expect(pr.signal == .waiting)
            #expect(pr.approvals.map(\.login) == ["alice", "bob"])
            #expect(pr.approvals.map(\.commitSHA) == ["sha-1", "old-sha"])
            #expect(pr.approvals.first?.avatarURL == URL(string: "https://avatars.githubusercontent.com/alice"))
            #expect(pr.approvals.first?.profileURL == URL(string: "https://github.com/alice"))
         }

    @Test func testAuthoritativeApprovalsPaginateAllOneHundredTwentyOneReviews() async throws { defer { finishFixtures() }
            let opinions = (0..<121).map { review("APPROVED", sha: "sha-1", login: "reviewer-\($0)") }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, reviews: Array(opinions.prefix(20)), nextReview: "reviews-2")]) },
                { request in
                    #expect(request.variables["id"] as? String == "pr-1")
                    #expect(request.variables["after"] as? String == "reviews-2")
                    return self.reviews(1, Array(opinions[20..<120]), next: "reviews-3")
                },
                { request in
                    #expect(request.variables["after"] as? String == "reviews-3")
                    return self.reviews(1, [opinions[120]])
                }
            ])
            let snapshot = try await client.fetch(repositories: [], includeRecentlyClosed: false)
            #expect(snapshot.open[0].reviewDecision == "APPROVED")
            #expect(snapshot.open[0].approvals.map(\.login) == (0..<121).map { "reviewer-\($0)" })
         }

    @Test func testRecentlyClosedIncludesMergedHeadForPostMergeCorrelation() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { request in
                    #expect(request.search.contains("is:open"))
                    #expect(request.variables["includeReviews"] as? Bool == true)
                    #expect(request.search.contains("repo:acme/repo"))
                    return self.search([])
                },
                { request in
                    #expect(request.search.contains("is:closed"))
                    #expect(request.variables["includeReviews"] as? Bool == false)
                    #expect(request.search.contains("author:octocat"))
                    let qualifier = request.search.split(separator: " ").first { $0.hasPrefix("closed:>=") }
                    let timestamp = qualifier.map { String($0.dropFirst("closed:>=".count)) }
                    #expect(timestamp.flatMap { ISO8601DateFormatter().date(from: $0) } != nil)
                    var merged = self.pr(7, decision: nil)
                    merged.removeValue(forKey: "latestOpinionatedReviews")
                    merged["state"] = "MERGED"
                    var draft = self.pr(8, decision: nil, draft: true, nextCheck: "draft-checks-2")
                    draft["state"] = "CLOSED"
                    return self.search([merged, draft])
                }
            ])
            let snapshot = try await client.fetch(repositories: ["acme/repo"], includeRecentlyClosed: true)
            #expect(snapshot.open.isEmpty)
            #expect(snapshot.recentlyClosed.map(\.number) == [7])
            #expect(snapshot.ignoredDraftIDs == ["acme/repo#8"])
            #expect(snapshot.recentlyClosed[0].state == "MERGED")
            #expect(snapshot.recentlyClosed[0].reviewDecision.isEmpty)
            #expect(snapshot.recentlyClosed[0].approvals.isEmpty)
            #expect(snapshot.recentlyClosed[0].headSHA == "sha-7")
            #expect(snapshot.recentlyClosed[0].branch == "feature-7")
            #expect(snapshot.recentlyClosed[0].repository == "acme/repo")
         }

    @Test func testRepositoryFiltersAreSeparateDeduplicatedAndCannotInjectQualifiers() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { request in
                    #expect(request.search.contains("repo:acme/repo"))
                    #expect(!(request.search.contains("repo:other/project")))
                    return self.search([self.pr(1)])
                },
                { request in
                    #expect(request.search.contains("repo:other/project"))
                    return self.search([])
                }
            ])
            let snapshot = try await client.fetch(repositories: [" acme/repo ", "ACME/REPO", "other/project"], includeRecentlyClosed: false)
            #expect(snapshot.open.count == 1)
            let (invalid, _) = makeClient([])
            do {
                _ = try await invalid.fetch(repositories: ["acme/repo is:closed"], includeRecentlyClosed: false)
                Issue.record("Invalid repository filter must fail before making a request")
            } catch { #expect(error.localizedDescription.contains("owner/repository")) }
         }

    @Test func testSearchCapThrowsRatherThanReturningTruncatedResults() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([viewer, { _ in self.search([], count: 1_001) }])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Search beyond GitHub's cap must fail")
            } catch { #expect(error.localizedDescription.contains("1,000")) }
         }

    @Test func testRepeatedSearchCursorThrowsInsteadOfLoopingOrReturningPartialResults() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1)], count: 3, next: "same") },
                { _ in self.search([self.pr(2)], count: 3, next: "same") }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Repeated cursor must fail")
            } catch { #expect(error.localizedDescription.contains("pagination")) }
         }

    @Test func testReviewHeadChangeDoesNotApplyAnApprovalToAnotherRevision() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, decision: nil,
                    reviews: [self.review("APPROVED", sha: "sha-1")], nextReview: "reviews-2")]) },
                { _ in self.reviews(2, [self.review("APPROVED", sha: "sha-2")]) }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Changed review head must fail, not turn green")
            } catch { #expect(error.localizedDescription.contains("incomplete")) }
         }

    @Test func testRepeatedReviewCursorDiscardsPartialApprovals() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1, reviews: [self.review("APPROVED", sha: "sha-1")], nextReview: "same")]) },
                { _ in self.reviews(1, [self.review("APPROVED", sha: "sha-1", login: "second")], next: "same") }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Repeated review cursor must discard partial approvals")
            } catch { #expect(error.localizedDescription.contains("pagination")) }
         }

    @Test func testMissingReviewCursorDiscardsPartialApprovals() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in
                    var node = self.pr(1)
                    node["latestOpinionatedReviews"] = [
                        "nodes": [self.review("APPROVED", sha: "sha-1")],
                        "pageInfo": ["hasNextPage": true, "endCursor": NSNull()]
                    ]
                    return self.search([node])
                }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Missing review cursor must not return partial approvals")
            } catch { #expect(error.localizedDescription.contains("pagination")) }
         }

    @Test func testMissingReviewPageDiscardsPartialSnapshot() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in self.search([self.pr(1), self.pr(2, nextReview: "reviews-2")]) },
                { _ in ["data": ["node": ["headRefOid": "sha-2", "latestOpinionatedReviews": NSNull()]]] }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Missing continuation must discard the whole snapshot")
            } catch { #expect(error.localizedDescription.contains("incomplete")) }
         }

    @Test func testGraphQLErrorsDiscardPartialData() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in ["data": ["search": ["nodes": []]], "errors": [["message": "Resource not accessible by personal access token"]]] }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("GraphQL partial data must not be a successful snapshot")
            } catch { #expect(error.localizedDescription.contains("Resource not accessible")) }
         }

    @Test func testHTTPPermissionFailureSurfacesWithoutExposingToken() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([{ _ in ["message": "Forbidden"] }], status: 403)
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("HTTP permission error must fail")
            } catch {
                #expect(error.localizedDescription.contains("403"))
                #expect(!(error.localizedDescription.contains("fixture-token")))
                guard case let APIError.github(failure) = error else {
                    Issue.record("Expected a typed GitHub permission failure"); return
                }
                #expect(failure.kind == .permissionDenied)
                #expect(!error.localizedDescription.lowercased().contains("rate limit"))
            }
         }

    @Test func testMissingPaginationCursorDoesNotSilentlyTruncateChecks() async throws { defer { finishFixtures() }
            let (client, _) = makeClient([
                viewer,
                { _ in
                    var node = self.pr(1)
                    node["commits"] = ["nodes": [["commit": ["id": "commit-1", "oid": "sha-1", "statusCheckRollup": [
                        "contexts": ["nodes": [], "pageInfo": ["hasNextPage": true, "endCursor": NSNull()]]
                    ]]]]]
                    return self.search([node])
                }
            ])
            do {
                _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
                Issue.record("Missing cursor must not hide check results")
            } catch { #expect(error.localizedDescription.contains("pagination")) }
         }

    @Test(arguments: [502, 503, 504])
    func transientServerFailuresAreNotRateLimits(status: Int) async throws { defer { finishFixtures() }
        let failure = try await fetchFailure(status: status, body: ["message": "fixture-token server detail"])
        #expect(failure.statusCode == status)
        #expect(failure.kind == .transient)
        #expect(!failure.localizedDescription.contains("fixture-token"))
        #expect(!failure.localizedDescription.contains("server detail"))
        #expect(!failure.localizedDescription.contains("rate limit"))
    }

    @Test func http429PreservesRetryAfterAndPrimaryReset() async throws { defer { finishFixtures() }
        let before = Date()
        let failure = try await fetchFailure(status: 429, headers: [
            "Retry-After": "120", "X-RateLimit-Reset": "1800000000", "X-RateLimit-Remaining": "0"
        ])
        #expect(failure.kind == .rateLimited)
        #expect(failure.statusCode == 429)
        let retry = try #require(failure.retryAfter)
        #expect(retry >= before.addingTimeInterval(120))
        #expect(retry <= Date().addingTimeInterval(120))
        #expect(failure.rateLimitReset == Date(timeIntervalSince1970: 1800000000))
        #expect(failure.rateLimitRemaining == 0)
    }

    @Test func http200StructuredPrimaryRateLimitDiscardsPartialData() async throws { defer { finishFixtures() }
        let failure = try await fetchFailure(status: 200, headers: [
            "X-RateLimit-Reset": "1800000000", "X-RateLimit-Remaining": "0"
        ], body: ["data": ["viewer": ["login": "partial"]], "errors": [
            ["type": "RATE_LIMITED", "message": "fixture-token"]
        ]])
        #expect(failure.statusCode == 200)
        #expect(failure.kind == .rateLimited)
        #expect(failure.rateLimitReset == Date(timeIntervalSince1970: 1800000000))
        #expect(!failure.localizedDescription.contains("fixture-token"))
    }

    @Test func http200RateLimitedTypeDoesNotRequireHeadersOrRecognizableMessage() async throws { defer { finishFixtures() }
        let failure = try await fetchFailure(status: 200, body: [
            "errors": [["type": "RATE_LIMITED", "message": "fixture-token"]]
        ])
        #expect(failure.kind == .rateLimited)
    }

    @Test func http200SecondaryRateLimitUsesMessageAndHTTPDate() async throws { defer { finishFixtures() }
        let failure = try await fetchFailure(status: 200, headers: [
            "Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT", "X-RateLimit-Remaining": "4953"
        ], body: ["errors": [["message": "You have exceeded a secondary rate limit. fixture-token"]]])
        #expect(failure.kind == .rateLimited)
        #expect(failure.retryAfter == Date(timeIntervalSince1970: 1445412480))
        #expect(failure.rateLimitRemaining == 4953)
        #expect(!failure.localizedDescription.contains("fixture-token"))
    }

    @Test func forbiddenWithExhaustedQuotaIsAnActualRateLimit() async throws { defer { finishFixtures() }
        let failure = try await fetchFailure(status: 403, headers: ["X-RateLimit-Remaining": "0"])
        #expect(failure.kind == .rateLimited)
    }

    private func fetchFailure(status: Int, headers: [String: String] = [:],
                              body: [String: Any] = ["message": "Forbidden"]) async throws -> GitHubAPIError {
        let (client, _) = makeClient([{ _ in body }], status: status, headers: headers)
        do {
            _ = try await client.fetch(repositories: [], includeRecentlyClosed: false)
        } catch let APIError.github(failure) {
            return failure
        }
        Issue.record("Expected a typed GitHub API failure")
        throw URLError(.badServerResponse)
    }

    private var viewer: GitHubFixture.Reply { { request in
        #expect(request.query.contains("BeaconViewer"))
        return ["data": ["viewer": ["login": "octocat"]]]
    } }

    private func makeClient(_ replies: [GitHubFixture.Reply], status: Int = 200,
                            headers: [String: String] = [:]) -> (GitHubClient, GitHubFixture) {
        let fixture = GitHubFixture(replies: replies, status: status, headers: headers)
        let key = UUID().uuidString
        GitHubURLProtocol.register(fixture, key: key)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-PRMonitor-Fixture": key]
        let session = URLSession(configuration: configuration)
        cleanups.append {
            session.invalidateAndCancel()
            fixture.assertFinished()
            GitHubURLProtocol.unregister(key)
        }
        return (GitHubClient(token: "fixture-token", session: session), fixture)
    }

    private func page(_ nodes: [[String: Any]], next: String? = nil) -> [String: Any] {
        ["nodes": nodes, "pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any? ?? NSNull()]]
    }

    private func search(_ nodes: [[String: Any]], count: Int? = nil, next: String? = nil) -> [String: Any] {
        var connection = page(nodes, next: next)
        connection["issueCount"] = count ?? nodes.count
        return ["data": ["search": connection]]
    }

    private func pr(_ number: Int, decision: String? = "APPROVED", checks: [[String: Any]] = [], draft: Bool = false,
                    nextCheck: String? = nil, reviews: [[String: Any]] = [], nextReview: String? = nil) -> [String: Any] {
        ["id": "pr-\(number)", "number": number, "title": "Pull request \(number)",
         "url": "https://github.com/acme/repo/pull/\(number)", "repository": ["nameWithOwner": "acme/repo"],
         "headRefOid": "sha-\(number)", "headRefName": "feature-\(number)", "state": "OPEN",
         "reviewDecision": decision as Any? ?? NSNull(), "isDraft": draft,
         "latestOpinionatedReviews": page(reviews, next: nextReview),
         "commits": ["nodes": [["commit": ["id": "commit-\(number)", "oid": "sha-\(number)",
                                           "statusCheckRollup": ["contexts": page(checks, next: nextCheck)]]]]]]
    }

    private func checkRun(_ id: String, status: String = "COMPLETED", conclusion: String? = nil) -> [String: Any] {
        ["__typename": "CheckRun", "id": id, "name": id, "status": status,
         "conclusion": conclusion as Any? ?? NSNull(), "detailsUrl": "https://github.com/acme/repo/actions/runs/1"]
    }

    private func status(_ id: String, state: String) -> [String: Any] {
        ["__typename": "StatusContext", "id": id, "context": id, "state": state, "targetUrl": NSNull()]
    }

    private func review(_ state: String, sha: String, submitted: Bool = true, author: Bool = true,
                        login: String = "reviewer", avatarURL: String? = nil, profileURL: String? = nil) -> [String: Any] {
        ["state": state, "commit": ["oid": sha],
         "submittedAt": submitted ? "2026-01-01T00:00:00Z" as Any : NSNull(),
         "author": author ? ["login": login, "avatarUrl": avatarURL ?? "https://avatars.githubusercontent.com/\(login)",
                             "url": profileURL ?? "https://github.com/\(login)"] as Any : NSNull()]
    }

    private func reviews(_ number: Int, _ nodes: [[String: Any]], next: String? = nil) -> [String: Any] {
        ["data": ["node": ["headRefOid": "sha-\(number)", "latestOpinionatedReviews": page(nodes, next: next)]]]
    }
}

private struct GitHubFixtureRequest {
    let query: String
    let variables: [String: Any]
    var search: String { variables["query"] as? String ?? "" }
}

private final class GitHubFixture {
    typealias Reply = (GitHubFixtureRequest) throws -> [String: Any]
    private let lock = NSLock()
    private var replies: [Reply]
    let status: Int
    let headers: [String: String]

    init(replies: [Reply], status: Int, headers: [String: String]) {
        self.replies = replies; self.status = status; self.headers = headers
    }

    func respond(to request: URLRequest) throws -> Data {
        #expect(request.url?.absoluteString == "https://api.github.com/graphql")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            body = data
        }
        let reply: Reply? = lock.withLock { replies.isEmpty ? nil : replies.removeFirst() }
        guard let reply, let body,
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let query = object["query"] as? String,
              let variables = object["variables"] as? [String: Any] else {
            Issue.record("Unexpected GitHub request or invalid GraphQL payload")
            throw URLError(.badServerResponse)
        }
        return try JSONSerialization.data(withJSONObject: reply(GitHubFixtureRequest(query: query, variables: variables)))
    }

    func assertFinished() {
        #expect(lock.withLock { replies.isEmpty }, "Expected GitHub requests were not consumed")
    }
}

private final class GitHubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: GitHubFixture] = [:]

    static func register(_ fixture: GitHubFixture, key: String) { lock.withLock { fixtures[key] = fixture } }
    static func unregister(_ key: String) { lock.withLock { _ = fixtures.removeValue(forKey: key) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "X-PRMonitor-Fixture") ?? ""
        guard let fixture = Self.lock.withLock({ Self.fixtures[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        do {
            let data = try fixture.respond(to: request)
            let headers = fixture.headers.merging(["Content-Type": "application/json"]) { first, _ in first }
            let response = HTTPURLResponse(url: request.url!, statusCode: fixture.status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}
