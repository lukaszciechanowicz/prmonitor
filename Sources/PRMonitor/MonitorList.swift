import PRMonitorCore

enum MonitorListFilter: String, CaseIterable, Identifiable {
    case all, needsAttention, healthy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .needsAttention: return "Needs attention"
        case .healthy: return "Healthy"
        }
    }

    func matches(_ signal: Signal) -> Bool {
        switch self {
        case .all: return true
        case .needsAttention:
            switch signal {
            case .failure, .waiting, .running, .unknown: return true
            case .idle, .success: return false
            }
        case .healthy: return signal == .success
        }
    }
}

struct MonitorList {
    struct Row: Identifiable, Equatable {
        let pr: PullRequest
        let runs: [StackRun]

        var id: String { pr.id }

        var signal: Signal {
            let prSignal = pr.signal
            if prSignal == .failure || runs.contains(where: { $0.signal == .failure }) {
                return .failure
            }
            if prSignal == .success && runs.allSatisfy({ $0.signal == .success || $0.signal == .idle }) {
                return .success
            }
            return .waiting
        }
    }

    let prs: [Row]
    let otherRuns: [StackRun]

    var isEmpty: Bool { prs.isEmpty && otherRuns.isEmpty }

    init(prs: [PullRequest], runs: [StackRun], filter: MonitorListFilter) {
        let prIDs = Set(prs.lazy.map(\.id))
        var linkedRuns: [String: [StackRun]] = [:]
        var otherRuns: [StackRun] = []
        for run in runs {
            if let prID = run.pullRequestID, prIDs.contains(prID) {
                linkedRuns[prID, default: []].append(run)
            } else if filter.matches(run.signal) {
                otherRuns.append(run)
            }
        }
        self.prs = prs.compactMap { pr in
            let row = Row(pr: pr, runs: linkedRuns[pr.id] ?? [])
            return filter == .all || filter.matches(row.signal) ? row : nil
        }
        self.otherRuns = otherRuns
    }
}
