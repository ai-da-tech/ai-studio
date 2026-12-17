import Foundation
import GRDB

public struct AgentActivity: Sendable, Equatable {
    public let tasks: Int
    public let turns: Int
    public let errors: Int
    public let accepted: Int
    public let rework: Int
    public let measured: Int
    public let tokens: Int
}

extension TaskStore {
    /// Count recorded task turns only. No prompts or answers leave the database.
    public func activity(handle: String, project: UUID, since: Date) throws -> AgentActivity {
        try writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT count(DISTINCT e.taskID), count(*),
                       count(json_extract(e.kind, '$.turn.error')),
                       count(json_extract(e.kind, '$.turn.cost')),
                       coalesce(sum(json_extract(e.kind, '$.turn.cost.inputTokens') +
                                    json_extract(e.kind, '$.turn.cost.outputTokens')), 0),
                       count(CASE WHEN f.outcome = 'accepted' THEN 1 END),
                       count(CASE WHEN f.outcome = 'rework' THEN 1 END)
                FROM taskEntry e JOIN task t ON t.id = e.taskID
                LEFT JOIN answerFeedback f ON f.entryID = e.id
                WHERE t.projectID = ? AND e.at >= ? AND json_extract(e.kind, '$.turn.agentID') = ?
                """, arguments: [project, since, handle])
            return AgentActivity(tasks: row?[0] ?? 0, turns: row?[1] ?? 0, errors: row?[2] ?? 0,
                                 accepted: row?[5] ?? 0, rework: row?[6] ?? 0,
                                 measured: row?[3] ?? 0, tokens: row?[4] ?? 0)
        }
    }
}

public enum AnswerFeedback: String, Sendable, CaseIterable {
    case accepted, rework
}

extension TaskEntry {
    public var reviewableAnswer: (agent: String, text: String)? {
        guard case .turn(let agent, _, let answer, _, nil, _) = kind,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (agent, answer)
    }
}

extension TaskStore {
    public func feedback(for task: UUID) throws -> [UUID: AnswerFeedback] {
        try writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT f.entryID, f.outcome FROM answerFeedback f
                JOIN taskEntry e ON f.entryID = e.id WHERE e.taskID = ?
                """, arguments: [task])
            var result: [UUID: AnswerFeedback] = [:]
            for row in rows { result[row["entryID"]] = AnswerFeedback(rawValue: row["outcome"]) }
            return result
        }
    }

    /// The author comes from the saved turn. A later handoff cannot change who receives credit.
    @discardableResult
    public func setFeedback(_ feedback: AnswerFeedback?, entryID: UUID, taskID: UUID) throws -> Bool {
        try writer.write { db in
            guard let entry = try TaskEntry.fetchOne(db, key: entryID),
                  entry.taskID == taskID, entry.reviewableAnswer != nil else { return false }
            if let feedback {
                try db.execute(sql: """
                    INSERT INTO answerFeedback(entryID, outcome) VALUES (?, ?)
                    ON CONFLICT(entryID) DO UPDATE SET outcome = excluded.outcome
                    """, arguments: [entryID, feedback.rawValue])
            } else {
                try db.execute(sql: "DELETE FROM answerFeedback WHERE entryID = ?", arguments: [entryID])
            }
            return true
        }
    }
}
