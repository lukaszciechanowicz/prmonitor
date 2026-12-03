import Foundation

/// Keeps only the correlation metadata needed by unresolved proposed runs.
public enum StackAssociations {
    public static func prepare(current: [PullRequest], saved: [PullRequest], ignoredDraftIDs: Set<String>) -> [PullRequest] {
        var indexed: [String: PullRequest] = [:]
        for var pr in saved where !ignoredDraftIDs.contains(pr.id) {
            // Absence from the authoritative open list must not resurrect old failures.
            pr.state = "CLOSED"
            indexed[pr.id] = pr
        }
        for pr in current where !ignoredDraftIDs.contains(pr.id) { indexed[pr.id] = pr }
        return indexed.values.sorted { $0.id < $1.id }
    }

    public static func unresolved(prs: [PullRequest], runs: [StackRun]) -> [PullRequest] {
        let pendingIDs = Set(runs.filter { [.waiting, .running, .unknown].contains($0.signal) }.compactMap(\.pullRequestID))
        return prs.filter { pendingIDs.contains($0.id) }.map { original in
            var pr = original
            pr.title = ""; pr.reviewDecision = ""; pr.isDraft = false
            pr.checks = original.checks.compactMap { check in
                guard let url = check.url, url.pathComponents.dropFirst().first == "stack",
                      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
                parts.query = nil; parts.fragment = nil
                return Check(id: check.id, name: "Run link", signal: .unknown, url: parts.url)
            }
            return pr
        }
    }
}
