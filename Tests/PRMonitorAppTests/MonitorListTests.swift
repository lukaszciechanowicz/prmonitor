import Foundation
import PRMonitorCore
import Testing
@testable import PRMonitor

@Suite struct MonitorListTests {
    @Test func filtersPullRequestsByReviewAndCIWithoutChangingOrder() {
        let waitingReview = pr(1, approved: false)
        let failedCI = pr(2, checks: [.failure])
        let runningCI = pr(3, checks: [.running])
        let unknownCI = pr(4, checks: [.unknown])
        let approved = pr(5, checks: [.success])
        let requests = [approved, runningCI, waitingReview, failedCI, unknownCI]

        let all = MonitorList(prs: requests, runs: [], filter: .all)
        #expect(all.prs.map(\.pr) == requests)
        #expect(all.prs.map(\.signal) == [.success, .waiting, .waiting, .failure, .waiting])
        #expect(!all.isEmpty)

        let attention = MonitorList(prs: requests, runs: [], filter: .needsAttention)
        #expect(attention.prs.map(\.pr) == [runningCI, waitingReview, failedCI, unknownCI])
        #expect(!attention.isEmpty)

        let healthy = MonitorList(prs: requests, runs: [], filter: .healthy)
        #expect(healthy.prs.map(\.pr) == [approved])
        #expect(!healthy.isEmpty)
    }

    @Test(arguments: [Signal.waiting, .running, .unknown, .failure])
    func linkedSpaceliftProblemsMakeApprovedPullRequestsNeedAttention(signal: Signal) {
        let approved = pr(1, checks: [.success])
        let pending = run("pending", signal: signal, prID: approved.id)
        let successful = run("successful", signal: .success, prID: approved.id)
        let runs = [pending, successful]
        let expected = MonitorList.Row(pr: approved, runs: runs)

        let all = MonitorList(prs: [approved], runs: runs, filter: .all)
        #expect(all.prs == [expected])
        #expect(all.otherRuns.isEmpty)

        let attention = MonitorList(prs: [approved], runs: runs, filter: .needsAttention)
        #expect(attention.prs == [expected])
        #expect(attention.prs.first?.signal == (signal == .failure ? .failure : .waiting))
        #expect(attention.otherRuns.isEmpty)
        #expect(!attention.isEmpty)

        let healthy = MonitorList(prs: [approved], runs: runs, filter: .healthy)
        #expect(healthy.prs.isEmpty)
        #expect(healthy.otherRuns.isEmpty)
        #expect(healthy.isEmpty)
    }

    @Test func healthyPullRequestsKeepLinkedSuccessAndNeutralIdleRunsInSourceOrder() {
        let first = pr(2, checks: [.success])
        let second = pr(1, checks: [.success])
        let secondSuccess = run("second", signal: .success, prID: second.id)
        let firstIdle = run("idle", signal: .idle, prID: first.id)
        let firstSuccess = run("first", signal: .success, prID: first.id)
        let runs = [secondSuccess, firstIdle, firstSuccess]
        let expected = [
            MonitorList.Row(pr: first, runs: [firstIdle, firstSuccess]),
            MonitorList.Row(pr: second, runs: [secondSuccess])
        ]

        let healthy = MonitorList(prs: [first, second], runs: runs, filter: .healthy)
        #expect(healthy.prs == expected)
        #expect(healthy.prs.map(\.id) == [first.id, second.id])
        #expect(healthy.prs.map(\.signal) == [.success, .success])
        #expect(healthy.otherRuns.isEmpty)

        let attention = MonitorList(prs: [first, second], runs: runs, filter: .needsAttention)
        #expect(attention.isEmpty)
    }

    @Test func pullRequestFailureOutranksSuccessfulLinkedRunsAndWaitingReview() {
        let failed = pr(1, approved: false, checks: [.failure])
        let successful = run("successful", signal: .success, prID: failed.id)
        let waiting = run("waiting", signal: .waiting, prID: failed.id)
        let list = MonitorList(prs: [failed], runs: [successful, waiting], filter: .needsAttention)

        #expect(list.prs.first?.signal == .failure)
        #expect(list.prs.first?.runs == [successful, waiting])
    }

    @Test func standalonePostmergeRunsAreFilteredIndividuallyInSourceOrder() {
        let waiting = run("waiting", signal: .waiting)
        let success = run("success", signal: .success, prID: "org/repo#closed")
        let failure = run("failure", signal: .failure, prID: "org/repo#merged")
        let unknown = run("unknown", signal: .unknown)
        let idle = run("idle", signal: .idle, prID: "org/repo#closed")
        let running = run("running", signal: .running)
        let runs = [waiting, success, failure, unknown, idle, running]

        let all = MonitorList(prs: [], runs: runs, filter: .all)
        #expect(all.prs.isEmpty)
        #expect(all.otherRuns == runs)
        #expect(!all.isEmpty)

        let attention = MonitorList(prs: [], runs: runs, filter: .needsAttention)
        #expect(attention.otherRuns == [waiting, failure, unknown, running])
        #expect(!attention.isEmpty)

        let healthy = MonitorList(prs: [], runs: runs, filter: .healthy)
        #expect(healthy.otherRuns == [success])
        #expect(!healthy.isEmpty)
    }

    @Test func childrenOfHiddenParentsNeverBecomeStandaloneRuns() {
        let healthyPR = pr(1, checks: [.success])
        let waitingPR = pr(2, approved: false)
        let healthyChild = run("healthy", signal: .success, prID: healthyPR.id)
        let waitingChild = run("waiting", signal: .success, prID: waitingPR.id)
        let requests = [healthyPR, waitingPR]
        let runs = [healthyChild, waitingChild]

        let attention = MonitorList(prs: requests, runs: runs, filter: .needsAttention)
        #expect(attention.prs == [MonitorList.Row(pr: waitingPR, runs: [waitingChild])])
        #expect(attention.otherRuns.isEmpty)

        let healthy = MonitorList(prs: requests, runs: runs, filter: .healthy)
        #expect(healthy.prs == [MonitorList.Row(pr: healthyPR, runs: [healthyChild])])
        #expect(healthy.otherRuns.isEmpty)
    }

    @Test func noMatchingRowsMakesTheFilteredListEmpty() {
        let waitingPR = pr(1, approved: false)
        let linkedSuccess = run("linked", signal: .success, prID: waitingPR.id)
        let standaloneIdle = run("idle", signal: .idle)
        let list = MonitorList(prs: [waitingPR], runs: [linkedSuccess, standaloneIdle], filter: .healthy)

        #expect(list.prs.isEmpty)
        #expect(list.otherRuns.isEmpty)
        #expect(list.isEmpty)
    }

    @Test(arguments: MonitorListFilter.allCases)
    func countsAllPullRequestsUsingLinkedSignalsRegardlessOfSelectedFilter(filter: MonitorListFilter) {
        let waitingReview = pr(1, approved: false)
        let failedCI = pr(2, checks: [.failure])
        let waitingSpacelift = pr(3, checks: [.success])
        let healthy = (4...17).map { pr($0, checks: [.success]) }
        let requests = [waitingReview, failedCI, waitingSpacelift] + healthy
        let linkedWaiting = run("linked-waiting", signal: .waiting, prID: waitingSpacelift.id)
        let standaloneFailure = run("postmerge-failure", signal: .failure, prID: "org/repo#merged")
        let standaloneSuccess = run("postmerge-success", signal: .success)
        let runs = [standaloneFailure, linkedWaiting, standaloneSuccess]
        let list = MonitorList(prs: requests, runs: runs, filter: filter)

        #expect(list.counts == MonitorList.Counts(all: 17, needsAttention: 3, healthy: 14))
        #expect(list.counts[.all] == 17)
        #expect(list.counts[.needsAttention] == 3)
        #expect(list.counts[.healthy] == 14)
        switch filter {
        case .all:
            #expect(list.prs.map(\.pr) == requests)
            #expect(list.otherRuns == [standaloneFailure, standaloneSuccess])
        case .needsAttention:
            #expect(list.prs.map(\.pr) == [waitingReview, failedCI, waitingSpacelift])
            #expect(list.otherRuns == [standaloneFailure])
        case .healthy:
            #expect(list.prs.map(\.pr) == healthy)
            #expect(list.otherRuns == [standaloneSuccess])
        }
    }

    @Test(arguments: MonitorListFilter.allCases)
    func standaloneRunsKeepListNonemptyWithoutIncreasingPullRequestCounts(filter: MonitorListFilter) {
        let waiting = run("postmerge-waiting", signal: .waiting, prID: "org/repo#merged")
        let success = run("postmerge-success", signal: .success)
        let list = MonitorList(prs: [], runs: [waiting, success], filter: filter)

        #expect(list.counts == MonitorList.Counts(all: 0, needsAttention: 0, healthy: 0))
        #expect(list.prs.isEmpty)
        #expect(!list.isEmpty)
        switch filter {
        case .all: #expect(list.otherRuns == [waiting, success])
        case .needsAttention: #expect(list.otherRuns == [waiting])
        case .healthy: #expect(list.otherRuns == [success])
        }
    }

    private func pr(_ number: Int, approved: Bool = true, checks: [Signal] = []) -> PullRequest {
        PullRequest(
            repository: "org/repo", number: number, title: "Change \(number)",
            url: URL(string: "https://github.com/org/repo/pull/\(number)")!,
            headSHA: "sha-\(number)", branch: "branch-\(number)",
            reviewDecision: approved ? "APPROVED" : "",
            checks: checks.enumerated().map { index, signal in
                Check(id: "check-\(index)", name: "CI \(index)", signal: signal)
            }
        )
    }

    private func run(_ id: String, signal: Signal, prID: String? = nil) -> StackRun {
        StackRun(
            stackID: "stack", stackName: "Stack", runID: id, state: signal.rawValue,
            signal: signal, url: URL(string: "https://example.com/runs/\(id)")!,
            pullRequestID: prID
        )
    }
}
