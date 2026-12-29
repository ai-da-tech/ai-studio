import Foundation
import GRDB

/// Advisory information only. Reading this snapshot never starts or stops a session.
public struct GoalOverview: Sendable {
    public struct Engine: Hashable, Sendable {
        public let agent: String
        public let provider: String
        public let model: String
    }

    public struct Spend: Sendable {
        public var tokens = 0
        public var records = 0
        public var estimated = false
    }

    public let prerequisites: [UUID: [ProjectTask]]
    public let bill: UsageBill
    public let bills: [Engine: UsageBill]
    public let blockers: [UUID: [ProjectTask]]
    public let usage: [Engine: Spend]
    public let tokens: Int

    public static func loadByAgent(_ tasks: [ProjectTask]) -> [String: Int] {
        var load: [String: Int] = [:]
        for task in tasks where task.status == .running {
            if let agent = task.assignee { load[agent, default: 0] += 1 }
        }
        return load
    }

    public static func elapsedMinutes(_ goal: ProjectTask, now: Date) -> Int {
        let end = goal.status == .done ? goal.updatedAt : now
        return max(0, Int(end.timeIntervalSince(goal.createdAt) / 60))
    }

    public init(tasks: [ProjectTask], links: [TaskStore.Dependency], records: [UsageRecord], rates: [String: TokenRates] = [:]) {
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        prerequisites = Dictionary(grouping: links, by: \.task).mapValues { links in
            links.compactMap { byID[$0.prerequisite] }.sorted { $0.title < $1.title }
        }
        bill = UsageBill(records, rates: rates)
        bills = Dictionary(grouping: records) {
            Engine(agent: $0.agentID, provider: $0.provider, model: $0.model)
        }.mapValues { UsageBill($0, rates: rates) }
        var blockers: [UUID: [ProjectTask]] = [:]
        for link in links {
            if let item = byID[link.prerequisite], item.status != .done {
                blockers[link.task, default: []].append(item)
            }
        }
        self.blockers = blockers
        var totals: [Engine: Spend] = [:]
        for record in records {
            let engine = Engine(agent: record.agentID, provider: record.provider, model: record.model)
            var spend = totals[engine] ?? Spend()
            spend.tokens += record.inputTokens + record.outputTokens
            spend.records += 1
            spend.estimated = spend.estimated || record.estimated
            totals[engine] = spend
        }
        usage = totals
        tokens = totals.values.reduce(0) { $0 + $1.tokens }
    }
}

extension TaskStore {
    public func projectDependencies(_ project: UUID) throws -> [Dependency] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT d.taskID, d.prerequisite FROM taskDependency d
                JOIN task t ON t.id = d.taskID WHERE t.projectID = ?
                """, arguments: [project]).map { Dependency(task: $0["taskID"], prerequisite: $0["prerequisite"]) }
        }
    }
}

public enum GoalAutomation {
    public static func reached(tokens: Int, minutes: Int, tokenLimit: Int, minuteLimit: Int) -> Bool {
        (tokenLimit > 0 && tokens >= tokenLimit) || (minuteLimit > 0 && minutes >= minuteLimit)
    }

    public static func eligible(_ task: ProjectTask, under goal: ProjectTask) -> Bool {
        task.parentID == goal.id && task.projectID == goal.projectID && task.assignee == nil &&
        task.status == .queued && (goal.status == .running || goal.status == .waiting)
    }

    public static func choose(from allowed: Set<String>, available: Set<String>, load: [String: Int]) -> String? {
        allowed.intersection(available).min { (load[$0, default: 0], $0) < (load[$1, default: 0], $1) }
    }
}
