import Foundation
import Testing
@testable import PRMonitorCore

@Suite final class MonitorSummaryTests {
    private func pr(_ number: Int = 1, review: String = "APPROVED", draft: Bool = false,
                    checks: [Check] = []) -> PullRequest {
        PullRequest(repository: "owner/repo", number: number, title: "Change", url: URL(string: "https://github.com/owner/repo/pull/\(number)")!,
                    headSHA: "abc", branch: "feature", reviewDecision: review, isDraft: draft, checks: checks)
    }
    private func run(_ signal: Signal) -> StackRun {
        StackRun(stackID: "infra", stackName: "Infra", runID: "run", state: "UNCONFIRMED", signal: signal,
                 url: URL(string: "https://example.app.spacelift.io/stack/infra/run/run")!, pullRequestID: "owner/repo#1")
    }
    @Test func testNoPRsIsWhiteAndAllApprovedAreGreen() { #expect(MonitorSummary.signal(prs: [], runs: [], hasError: false) == .idle)
    #expect(MonitorSummary.signal(prs: [pr(), pr(2)], runs: [], hasError: false) == .success)
         }
    @Test func testAnyWaitingReviewDraftOrChangesRequestedIsYellow() { for item in [pr(review: "REVIEW_REQUIRED"), pr(review: ""), pr(review: "CHANGES_REQUESTED"), pr(draft: true)] {
        #expect(MonitorSummary.signal(prs: [pr(2), item], runs: [], hasError: false) == .waiting)
    }
         }
    @Test func testFailureOverridesApprovalAndWaitingAcrossPRs() { let failed = pr(checks: [Check(id: "ci", name: "CI", signal: .failure)])
    #expect(MonitorSummary.signal(prs: [failed, pr(2, review: "REVIEW_REQUIRED")], runs: [], hasError: false) == .failure)
         }
    @Test func testRunningOrUnknownTestsCannotReportGreen() { for signal in [Signal.running, .waiting, .unknown] {
        #expect(pr(checks: [Check(id: "ci", name: "CI", signal: signal)]).signal == .waiting)
    }
         }
    @Test func testSpaceliftAfterMergeStillControlsStatusWithNoOpenPRs() { #expect(MonitorSummary.signal(prs: [], runs: [run(.waiting)], hasError: false) == .waiting)
    #expect(MonitorSummary.signal(prs: [], runs: [run(.failure)], hasError: false) == .failure)
    #expect(MonitorSummary.signal(prs: [pr()], runs: [run(.running)], hasError: false) == .waiting)
         }
    @Test func testAPIErrorDoesNotLeaveApprovedPRsGreenOrHideFailures() { #expect(MonitorSummary.signal(prs: [pr()], runs: [], hasError: true) == .waiting)
    #expect(MonitorSummary.signal(prs: [], runs: [], hasError: true) == .waiting)
    #expect(MonitorSummary.signal(prs: [pr()], runs: [run(.failure)], hasError: true) == .failure)
         }
    @Test func testSoundFingerprintIgnoresOrderButChangesOnReviewAndChecksAndRunState() { let first = pr(), second = pr(2)
    let fingerprint = MonitorSummary.fingerprint(prs: [first, second], runs: [])
    #expect(fingerprint == MonitorSummary.fingerprint(prs: [second, first], runs: []))
    #expect(fingerprint != MonitorSummary.fingerprint(prs: [pr(review: "REVIEW_REQUIRED"), second], runs: []))
    #expect(fingerprint != MonitorSummary.fingerprint(prs: [pr(checks: [Check(id: "ci", name: "CI", signal: .running)]), second], runs: []))
    #expect(MonitorSummary.fingerprint(prs: [], runs: [run(.waiting)]) != MonitorSummary.fingerprint(prs: [], runs: []))
    var advanced = run(.running); advanced.state = "APPLYING"
    #expect(MonitorSummary.fingerprint(prs: [], runs: [run(.waiting)]) != MonitorSummary.fingerprint(prs: [], runs: [advanced]))
         }
}
