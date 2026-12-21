import Foundation
import GRDB

public enum TaskTokenMetric: String, CaseIterable, Sendable {
    case total, uncached, cached, output

    public static func goalKey(_ id: UUID) -> String { "goalTokenLimit." + id.uuidString }

    public func key(_ task: UUID) -> String {
        let prefix = self == .total ? "tokenLimit." : "tokenLimit.\(rawValue)."
        return prefix + task.uuidString
    }

    public func used(_ spend: [AgentSpend]) -> Int {
        spend.reduce(0) { sum, row in
            switch self {
            case .total: sum + row.tokens
            case .uncached: sum + max(0, row.inputTokens - row.cachedTokens)
            case .cached: sum + row.cachedTokens
            case .output: sum + row.outputTokens
            }
        }
    }

    public func reached(_ limit: Int, spend: [AgentSpend]) -> Bool {
        limit > 0 && used(spend) >= limit
    }
}

/// Tokens one model turn took, and for whom: the agent, its model and the task or chat it worked on.
public struct UsageRecord: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var projectID: UUID?
    public var taskID: UUID?
    public var chatID: UUID?
    public var agentID: String
    public var provider: String
    public var model: String
    public var inputTokens: Int
    public var outputTokens: Int
    /// The part of `inputTokens` read from the prompt cache.
    public var cachedTokens: Int
    /// The part of `inputTokens` written to the prompt cache.
    public var cacheWriteTokens: Int
    /// Guessed from what an ACP agent said, as it told no count of its own (`ACPUsageEstimate`).
    public var estimated: Bool
    public var at: Date

    public init(id: UUID = UUID(), projectID: UUID? = nil, taskID: UUID? = nil, chatID: UUID? = nil, agentID: String,
                provider: String, model: String, inputTokens: Int, outputTokens: Int, cachedTokens: Int = 0, cacheWriteTokens: Int = 0,
                estimated: Bool = false, at: Date = .now) {
        self.id = id
        self.projectID = projectID
        self.taskID = taskID
        self.chatID = chatID
        self.agentID = agentID
        self.provider = provider
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.estimated = estimated
        self.at = at
    }
}

extension UsageRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "usage"
}

/// An agent's tokens summed up, on one model.
public struct AgentSpend: Hashable, Sendable, Identifiable {
    public let agentID: String
    public let model: String
    public let inputTokens: Int
    public let outputTokens: Int
    /// The part of `inputTokens` read from the prompt cache.
    public var cachedTokens: Int = 0
    /// The part of `inputTokens` written to it.
    public var cacheWriteTokens: Int = 0
    /// The part of the tokens that was guessed (`UsageRecord.estimated`).
    public var estimatedTokens: Int = 0
    public var id: String { agentID + "·" + model }
    public var tokens: Int { inputTokens + outputTokens }
}

/// A task's tokens summed up — or, with no task, those of chats and agents working outside tasks.
public struct TaskSpend: Hashable, Sendable, Identifiable {
    public let taskID: UUID?
    public let inputTokens: Int
    public let outputTokens: Int
    /// The part of `inputTokens` read from the prompt cache.
    public let cachedTokens: Int
    /// The part of `inputTokens` written to it.
    public var cacheWriteTokens: Int = 0
    /// The part of the tokens that was guessed (`UsageRecord.estimated`).
    public var estimatedTokens: Int = 0
    public var id: String { taskID?.uuidString ?? "-" }
    public var tokens: Int { inputTokens + outputTokens }
}

/// Spend: every model turn's tokens, summed by agent for a task, a chat or a project.
public struct UsageStore: Sendable {
    public func goalLimitReached(_ limit: Int, root: UUID) throws -> Bool {
        guard limit > 0 else { return false }
        return try TaskTokenMetric.total.reached(limit, spend: spend(inTaskTree: root))
    }

    let writer: any DatabaseWriter

    /// Keeps a turn's tokens; a record of none is left out — Claude Code's turn end told 0/0 as a row of its own.
    public func record(_ record: UsageRecord) throws {
        guard record.inputTokens + record.outputTokens + record.cachedTokens + record.cacheWriteTokens > 0 else { return }
        try writer.write { db in try record.insert(db) }
    }

    public func spend(ofTask id: UUID) throws -> [AgentSpend] {
        try totals(Column("taskID") == id)
    }

    /// One snapshot for the task header, without decoding every descendant's full record.
    public func spend(inTaskTree root: UUID) throws -> [AgentSpend] {
        let filter: SQL = """
            taskID IN (
                WITH RECURSIVE descendants(id) AS (
                    SELECT \(root)
                    UNION SELECT t.id FROM task t JOIN descendants d ON t.parentID = d.id
                )
                SELECT id FROM descendants
            )
            """
        return try totals(filter.sqlExpression)
    }

    /// Several tasks' tokens together, as a goal's with its subtasks'.
    public func spend(ofTasks ids: [UUID]) throws -> [AgentSpend] {
        try totals(ids.contains(Column("taskID")))
    }

    /// Each task's tokens, by task: a goal's own and each subtask's. Tasks that spent nothing are left out.
    public func spendByTask(_ ids: [UUID]) throws -> [TaskSpend] {
        try writer.read { db in
            try Row.fetchAll(db, UsageRecord.filter(ids.contains(Column("taskID")))
                .select(Column("taskID"), sum(Column("inputTokens")).forKey("input"), sum(Column("outputTokens")).forKey("output"),
                        sum(Column("cachedTokens")).forKey("cached"), sum(Column("cacheWriteTokens")).forKey("written"), Self.guessed)
                .group(Column("taskID")))
            .map { TaskSpend(taskID: $0["taskID"], inputTokens: $0["input"] ?? 0, outputTokens: $0["output"] ?? 0, cachedTokens: $0["cached"] ?? 0,
                             cacheWriteTokens: $0["written"] ?? 0, estimatedTokens: $0["guessed"] ?? 0) }
        }
    }

    /// Several tasks' model turns, the earliest first.
    public func records(ofTasks ids: [UUID]) throws -> [UsageRecord] {
        try writer.read { db in try UsageRecord.filter(ids.contains(Column("taskID"))).order(Column("at")).fetchAll(db) }
    }

    /// Each of a task's model turns, the earliest first: for its spend over time.
    public func records(ofTask id: UUID) throws -> [UsageRecord] {
        try writer.read { db in try UsageRecord.filter(Column("taskID") == id).order(Column("at")).fetchAll(db) }
    }

    public func spend(ofChat id: UUID) throws -> [AgentSpend] {
        try totals(Column("chatID") == id)
    }

    /// A project's spend since a date, as for this month.
    public func spend(ofProject id: UUID, since date: Date) throws -> [AgentSpend] {
        try totals(Column("projectID") == id && Column("at") >= date)
    }

    /// A project's spend since a date by task, the largest first; what was spent outside tasks comes as one.
    public func spendByTask(ofProject id: UUID, since date: Date) throws -> [TaskSpend] {
        try writer.read { db in
            let rows = try Row.fetchAll(db, UsageRecord.filter(Column("projectID") == id && Column("at") >= date)
                .select(Column("taskID"), sum(Column("inputTokens")).forKey("input"), sum(Column("outputTokens")).forKey("output"),
                        sum(Column("cachedTokens")).forKey("cached"), sum(Column("cacheWriteTokens")).forKey("written"), Self.guessed)
                .group(Column("taskID")))
            return rows.map { TaskSpend(taskID: $0["taskID"], inputTokens: $0["input"] ?? 0, outputTokens: $0["output"] ?? 0, cachedTokens: $0["cached"] ?? 0,
                                        cacheWriteTokens: $0["written"] ?? 0, estimatedTokens: $0["guessed"] ?? 0) }
                .sorted { $0.tokens > $1.tokens }
        }
    }

    /// The guessed part of a sum's tokens.
    private static let guessed = SQL("SUM(CASE WHEN estimated THEN inputTokens + outputTokens ELSE 0 END)").forKey("guessed")

    private func totals(_ filter: SQLExpression) throws -> [AgentSpend] {
        try writer.read { db in
            let rows = try Row.fetchAll(db, UsageRecord.filter(filter)
                .select(Column("agentID"), Column("model"), sum(Column("inputTokens")).forKey("input"), sum(Column("outputTokens")).forKey("output"),
                        sum(Column("cachedTokens")).forKey("cached"), sum(Column("cacheWriteTokens")).forKey("written"), Self.guessed)
                .group(Column("agentID"), Column("model")))
            return rows.map { AgentSpend(agentID: $0["agentID"], model: $0["model"], inputTokens: $0["input"] ?? 0, outputTokens: $0["output"] ?? 0,
                                    cachedTokens: $0["cached"] ?? 0, cacheWriteTokens: $0["written"] ?? 0, estimatedTokens: $0["guessed"] ?? 0) }
                .sorted { $0.tokens > $1.tokens }
        }
    }
}
