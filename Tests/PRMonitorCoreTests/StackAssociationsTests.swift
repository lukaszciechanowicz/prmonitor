import Foundation
import Testing
@testable import PRMonitorCore

@Suite final class StackAssociationsTests {
    private var pr: PullRequest {
        PullRequest(repository: "owner/repo", number: 7, title: "Private title", url: URL(string: "https://github.com/owner/repo/pull/7")!,
                    headSHA: "old-head", branch: "feature", checks: [
                        Check(id: "sl", name: "Spacelift", signal: .waiting, url: URL(string: "https://account.app.spacelift.io/stack/infra/run/preview?x=1#log")!),
                        Check(id: "ci", name: "CI", signal: .success, url: URL(string: "https://github.com/owner/repo/actions/runs/1")!)])
    }
    private func run(_ signal: Signal) -> StackRun {
        StackRun(stackID: "infra", stackName: "Infra", runID: "preview", state: "PENDING_REVIEW", signal: signal,
                 url: URL(string: "https://account.app.spacelift.io/stack/infra/run/preview")!, pullRequestID: pr.id)
    }
    @Test func testOutstandingPreviewSurvivesRestartOutsideRecentClosedWindow() throws { let saved = StackAssociations.unresolved(prs: [pr], runs: [run(.waiting)])
    let disk = try JSONEncoder().encode(saved)
    let reloaded = try JSONDecoder().decode([PullRequest].self, from: disk)
    let next = StackAssociations.prepare(current: [], saved: reloaded, ignoredDraftIDs: [])
    #expect(next.map(\.state) == ["CLOSED"])
    #expect(next.first?.headSHA == "old-head")
    #expect(next.first?.checks.first?.url?.absoluteString == "https://account.app.spacelift.io/stack/infra/run/preview")
    #expect(next.first?.checks.map(\.id) == ["sl"])
    #expect(next.first?.title == "")
    #expect(StackAssociations.unresolved(prs: next, runs: [run(.success)]).isEmpty)
         }
    @Test func testCurrentHeadAndReopenedPRReplaceSavedCorrelation() { var updated = pr; updated.headSHA = "new-head"
    let next = StackAssociations.prepare(current: [updated], saved: [pr], ignoredDraftIDs: [])
    #expect(next.count == 1)
    #expect(next.first?.state == "OPEN")
    #expect(next.first?.headSHA == "new-head")
         }
    @Test func testDraftEvictsPersistedAndCurrentCorrelationsWithoutDroppingOtherPostMergeRuns() throws {
    var other = pr; other.number = 8; other.headSHA = "other-head"
    var otherRun = run(.running); otherRun.pullRequestID = other.id
    let saved = StackAssociations.unresolved(prs: [pr, other], runs: [run(.waiting), otherRun])
    let disk = try JSONEncoder().encode(saved)
    let reloaded = try JSONDecoder().decode([PullRequest].self, from: disk)
    let next = StackAssociations.prepare(current: [pr], saved: reloaded, ignoredDraftIDs: [pr.id])
    #expect(next.map(\.id) == [other.id])
    #expect(next.first?.state == "CLOSED")
    #expect(next.first?.headSHA == "other-head")
    #expect(next.first?.checks.first?.url?.absoluteString == "https://account.app.spacelift.io/stack/infra/run/preview")
    #expect(StackAssociations.unresolved(prs: next, runs: [run(.waiting)]).isEmpty)
         }
    @Test func testOnlyUnresolvedLinkedRunsRetainMetadata() { for signal in [Signal.waiting, .running, .unknown] {
        #expect(StackAssociations.unresolved(prs: [pr], runs: [run(signal)]).map(\.id) == [pr.id])
    }
    for signal in [Signal.success, .idle, .failure] {
        #expect(StackAssociations.unresolved(prs: [pr], runs: [run(signal)]).isEmpty)
    }
    var unrelated = run(.waiting); unrelated.pullRequestID = "other/repo#1"
    #expect(StackAssociations.unresolved(prs: [pr], runs: [unrelated]).isEmpty)
         }
}
