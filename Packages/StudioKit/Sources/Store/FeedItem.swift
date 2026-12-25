import Foundation

/// A run keeps its identity when its source is renamed or removed.
public enum FeedItem: Identifiable, Sendable {
    case run(AutomationRun)
    case job(ServerJob)

    public enum ID: Hashable, Sendable {
        case run(UUID)
        case job(UUID)
    }

    public var id: ID {
        switch self {
        case .run(let run): .run(run.id)
        case .job(let job): .job(job.id)
        }
    }

    public var date: Date {
        switch self {
        case .run(let run): run.startedAt
        case .job(let job): job.finishedAt ?? job.startedAt ?? job.runAt
        }
    }

    public enum Filter: Hashable, Sendable {
        case all, automations, jobs, requests, errors
        public var showsRequests: Bool { self == .all || self == .requests }
    }

    public static func merged(runs: [AutomationRun], jobs: [ServerJob], scenarios: [Automation], query: String, filter: Filter = .all) -> [FeedItem] {
        guard filter != .requests else { return [] }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let index = Dictionary(scenarios.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (runs.map(FeedItem.run) + jobs.map(FeedItem.job)).filter { item in
            switch (filter, item) {
            case (.automations, .job), (.jobs, .run): return false
            case (.errors, .run(let run)):
                guard run.outcome == .failed || run.error != nil else { return false }
            case (.errors, .job(let job)):
                guard job.problem != nil || ["failed", "missed", "rolledBack", "rollbackFailed", "needsAttention"].contains(job.state) else { return false }
            default: break
            }
            if search.isEmpty { return true }
            let terms: [String?]
            switch item {
            case .run(let run):
                let scenario = index[run.automationID]
                terms = [scenario?.name, scenario?.agentID, run.reason, run.error]
            case .job(let job):
                terms = [job.name, job.server, job.problem, job.state]
            }
            return terms.compactMap { $0 }.joined(separator: " ").localizedStandardContains(search)
        }.sorted { $0.date > $1.date }
    }
}
