import Foundation
import GRDB

/// Durable progress for a single turn. Tool output and credentials are not copied into the journal.
public struct TaskJournal: Codable, Sendable, Identifiable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public let tool: String
        public let succeeded: Bool
        public let files: [String]
        public let check: String?

        public init(tool: String, succeeded: Bool, files: [String], subject: String = "") {
            let words = subject.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
            let commands = ["swift test", "swift build", "cargo test", "cargo build", "go test", "go build",
                            "flutter test", "flutter build", "flutter analyze", "git diff", "bash scripts/build.sh",
                            "xcodebuild test", "xcodebuild build", "make test", "make check"]
            if ["run_tests", "build_project", "test_project", "run_checks"].contains(tool) {
                check = tool
            } else if commands.contains(words) {
                check = words
            } else {
                check = nil
            }
            self.tool = tool
            self.succeeded = succeeded
            self.files = files
        }
    }

    public enum Outcome: String, Codable, Sendable { case pending, interrupted, answered }
    public let id: UUID
    public let taskID: UUID
    public let agent: String
    public let started: Date
    public var steps: [Step] = []
    public var before: [String: String] = [:]
    public var after: [String: String] = [:]
    public var outcome: Outcome = .pending

    public init(id: UUID, taskID: UUID, agent: String, started: Date = .now) {
        self.id = id
        self.taskID = taskID
        self.agent = agent
        self.started = started
    }

    public var changedFiles: Set<String> { Set(steps.flatMap(\.files)) }

    public func conflicts(with other: Self) -> Set<String> {
        guard taskID != other.taskID else { return [] }
        return changedFiles.intersection(other.changedFiles)
    }

    public var summary: String {
        let done = steps.filter(\.succeeded).suffix(8).map { $0.check ?? $0.tool }
        let failed = steps.filter { !$0.succeeded }.suffix(5).map { $0.check ?? $0.tool }
        let paths = changedFiles.sorted().prefix(12)
        return ["Successful calls: " + done.joined(separator: ", "),
                "Failed or denied calls: " + failed.joined(separator: ", "),
                "Reported paths: " + paths.joined(separator: ", ")].joined(separator: "\n")
    }
}

extension TaskStore {
    public func saveJournal(_ journal: TaskJournal) throws {
        let data = try JSONEncoder().encode(journal)
        try writer.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO taskJournal(id, taskID, started, payload)
                SELECT ?, id, ?, ? FROM task WHERE id = ?
                """, arguments: [journal.id, journal.started, data, journal.taskID])
        }
    }

    public func journals(for task: UUID, count: Int = 30) throws -> [TaskJournal] {
        try writer.read { db in
            let rows = try Data.fetchAll(db, sql: """
                SELECT payload FROM taskJournal WHERE taskID = ? ORDER BY started DESC, rowid DESC LIMIT ?
                """, arguments: [task, max(0, count)])
            return try rows.map { try JSONDecoder().decode(TaskJournal.self, from: $0) }
        }
    }
}
