import Foundation
import GRDB

/// A launch is consumed only after a successful handoff. Failures require explicit retry.
public struct GoalQueue: Codable, Sendable {
    public enum Priority: Int, Codable, Sendable, CaseIterable { case background, normal, urgent }
    public struct Request: Codable, Sendable {
        public let choices: Set<String>
        public var priority: Priority = .normal
        public var failed = false
    }

    public var requests: [UUID: Request] = [:]
    public var pool: Set<String> = []
    public var balance = false
    public var autoStart = false
    public init() {}

    public mutating func enqueue(_ id: UUID, choices: Set<String>) {
        requests[id] = Request(choices: choices)
    }

    public mutating func finish(_ id: UUID, accepted: Bool) {
        if accepted { requests[id] = nil } else { requests[id]?.failed = true }
    }

    public var hasReadyRequests: Bool { requests.values.contains { !$0.failed } }

    public var ordered: [UUID] {
        requests.filter { !$0.value.failed }.sorted {
            if $0.value.priority != $1.value.priority { return $0.value.priority.rawValue > $1.value.priority.rawValue }
            return $0.key.uuidString < $1.key.uuidString
        }.map(\.key)
    }

    public func candidate(_ id: UUID, available: Set<String>, load: [String: Int],
                          running: Int, projectLimit: Int, agentLimit: Int) -> String? {
        guard let request = requests[id], !request.failed, projectLimit <= 0 || running < projectLimit else { return nil }
        let free = available.filter { agentLimit <= 0 || load[$0, default: 0] < agentLimit }
        return GoalAutomation.choose(from: request.choices, available: free, load: load)
    }
}

extension TaskStore {
    public func prerequisitesComplete(_ task: UUID) throws -> Bool {
        try writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS (SELECT 1 FROM taskDependency d JOIN task t ON t.id = d.prerequisite
                WHERE d.taskID = ? AND t.status != 'done')
                """, arguments: [task]) == true
        }
    }
}
