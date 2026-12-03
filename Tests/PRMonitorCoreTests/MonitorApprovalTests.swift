import Foundation
import Testing
@testable import PRMonitorCore

@Suite final class MonitorApprovalTests {
    private var legacyJSON: Data {
        Data(#"""
        {
          "repository": "owner/repo",
          "number": 7,
          "title": "Infrastructure change",
          "url": "https://github.com/owner/repo/pull/7",
          "headSHA": "old-head",
          "branch": "feature/infra",
          "state": "MERGED",
          "reviewDecision": "APPROVED",
          "isDraft": false,
          "checks": [{
            "id": "spacelift-preview",
            "name": "Spacelift",
            "signal": "waiting",
            "detail": "Pending review",
            "url": "https://account.app.spacelift.io/stack/infra/run/preview"
          }]
        }
        """#.utf8)
    }

    private var approval: PullRequestApproval {
        PullRequestApproval(login: "Reviewer", avatarURL: URL(string: "https://avatars.githubusercontent.com/u/42?v=4")!,
                            profileURL: URL(string: "https://github.com/Reviewer")!, commitSHA: "old-head")
    }

    @Test func legacyFullPullRequestDefaultsOnlyApprovals() throws {
        let decoded = try JSONDecoder().decode(PullRequest.self, from: legacyJSON)
        let expected = PullRequest(
            repository: "owner/repo", number: 7, title: "Infrastructure change",
            url: URL(string: "https://github.com/owner/repo/pull/7")!, headSHA: "old-head", branch: "feature/infra",
            state: "MERGED", reviewDecision: "APPROVED", isDraft: false,
            checks: [Check(id: "spacelift-preview", name: "Spacelift", signal: .waiting, detail: "Pending review",
                           url: URL(string: "https://account.app.spacelift.io/stack/infra/run/preview")!)])
        #expect(decoded == expected)
        #expect(decoded.approvals.isEmpty)
    }

    @Test func legacyCompatibilityDoesNotDefaultExistingRequiredFields() throws {
        var object = try #require(JSONSerialization.jsonObject(with: legacyJSON) as? [String: Any])
        object.removeValue(forKey: "reviewDecision")
        let incomplete = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PullRequest.self, from: incomplete)
        }
    }

    @Test func approvalsRoundTripWithReviewerURLsAndRevision() throws {
        var original = try JSONDecoder().decode(PullRequest.self, from: legacyJSON)
        let earlierApproval = PullRequestApproval(
            login: "EarlierReviewer", avatarURL: URL(string: "https://avatars.githubusercontent.com/u/99?v=4")!,
            profileURL: URL(string: "https://github.com/EarlierReviewer")!, commitSHA: "earlier-head")
        original.approvals = [approval, earlierApproval]

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PullRequest.self, from: data)
        #expect(decoded == original)
        #expect(decoded.approvals == [approval, earlierApproval])
        #expect(decoded.approvals.map(\.id) == ["reviewer", "earlierreviewer"])
    }

    @Test(arguments: ["", "APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED"])
    func reviewerMetadataDoesNotChangeSignalsLabelsOrSoundFingerprint(reviewDecision: String) throws {
        var original = try JSONDecoder().decode(PullRequest.self, from: legacyJSON)
        original.reviewDecision = reviewDecision
        original.checks = [Check(id: "ci", name: "CI", signal: .success)]
        let changedReviewer = PullRequestApproval(
            login: "AnotherReviewer", avatarURL: URL(string: "https://avatars.githubusercontent.com/u/100?v=5")!,
            profileURL: URL(string: "https://github.com/AnotherReviewer")!, commitSHA: "earlier-head")

        for isDraft in [false, true] {
            original.isDraft = isDraft
            let fingerprint = MonitorSummary.fingerprint(prs: [original], runs: [])
            for metadata in [[approval], [changedReviewer], [approval, changedReviewer]] {
                var updated = original
                updated.approvals = metadata
                #expect(updated != original)
                #expect(updated.signal == original.signal)
                #expect(updated.reviewLabel == original.reviewLabel)
                #expect(MonitorSummary.signal(prs: [updated], runs: [], hasError: false)
                        == MonitorSummary.signal(prs: [original], runs: [], hasError: false))
                #expect(MonitorSummary.fingerprint(prs: [updated], runs: []) == fingerprint)
            }
        }
    }

    @Test func legacySavedPullRequestStillCorrelatesAnOutstandingRun() throws {
        let saved = try JSONDecoder().decode(PullRequest.self, from: legacyJSON)
        let prepared = StackAssociations.prepare(current: [], saved: [saved], ignoredDraftIDs: [])
        var expected = saved
        expected.state = "CLOSED"
        #expect(prepared == [expected])

        var run = StackRun(stackID: "infra", stackName: "Infra", runID: "preview", state: "PENDING_REVIEW",
                           signal: .waiting, url: URL(string: "https://account.app.spacelift.io/stack/infra/run/preview")!,
                           pullRequestID: saved.id)
        let retained = StackAssociations.unresolved(prs: prepared, runs: [run])
        #expect(retained.map(\.id) == [saved.id])
        #expect(retained.first?.headSHA == saved.headSHA)
        #expect(retained.first?.branch == saved.branch)
        #expect(retained.first?.checks.first?.url == run.url)
        #expect(retained.first?.approvals == [])
        run.signal = .success
        #expect(StackAssociations.unresolved(prs: prepared, runs: [run]).isEmpty)
    }
}
