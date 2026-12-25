import Foundation
import GRDB

/// One thing an agent keeps between conversations: about the user, how they like to work, or a project's
/// decisions. Everywhere when it has no project; the user reads, edits and deletes them in Agents → Rules, Skills & Templates → Memory.
public struct MemoryNote: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    /// The project it is about; nil for everywhere.
    public var projectID: UUID?
    public var text: String
    /// Who kept it: an agent's handle, or "user".
    public var author: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), projectID: UUID? = nil, text: String, author: String, createdAt: Date = .now) {
        self.id = id
        self.projectID = projectID
        self.text = text
        self.author = author
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }

    /// The 8 characters of its id an agent names it by.
    public var shortID: String { String(id.uuidString.lowercased().prefix(8)) }
}

extension MemoryNote: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "memory"
}

public struct MemoryStore: Sendable {
    let writer: any DatabaseWriter

    /// What an agent working on `projectID` knows: the notes for everywhere and that project's, oldest first.
    public func notes(for projectID: UUID?) throws -> [MemoryNote] {
        try writer.read { db in
            let scope = projectID.map { Column("projectID") == nil || Column("projectID") == $0 } ?? (Column("projectID") == nil)
            return try MemoryNote.filter(scope).order(Column("createdAt")).fetchAll(db)
        }
    }

    /// Only learn fixed command names. Never retain arguments, tool output, paths or model replies.
    public func learnChecks(from journal: TaskJournal, projectID: UUID) throws -> Bool {
        guard journal.outcome == .answered, journal.verification != nil else { return false }
        let allowed: Set<String> = ["swift test", "swift build", "cargo test", "cargo build", "go test", "go build",
                                    "flutter test", "flutter build", "flutter analyze", "bash scripts/build.sh",
                                    "xcodebuild test", "xcodebuild build", "make test", "make check",
                                    "run_tests", "build_project", "test_project", "run_checks"]
        var passed = Set<String>()
        var failed = Set<String>()
        for step in journal.steps {
            if step.isEdit { passed.removeAll() }
            guard let name = step.check, allowed.contains(name) else { continue }
            if step.succeeded { passed.insert(name) }
            else { failed.insert(name); passed.remove(name) }
        }
        guard !passed.isEmpty else { return false }
        return try writer.write { db in
            var known = Set(try MemoryNote.filter(Column("projectID") == projectID).fetchAll(db).map(\.text))
            var changed = false
            for name in passed.sorted() {
                let text = failed.contains(name)
                    ? "Previously failed and later passed in this project: " + name
                    : "Previously passed after edits in this project: " + name
                guard known.insert(text).inserted else { continue }
                try MemoryNote(projectID: projectID, text: text, author: "project").insert(db)
                changed = true
            }
            return changed
        }
    }

    /// Every note, for Settings.
    public func all() throws -> [MemoryNote] {
        try writer.read { db in try MemoryNote.order(Column("createdAt")).fetchAll(db) }
    }

    public func save(_ note: MemoryNote) throws {
        var note = note
        note.updatedAt = .now
        try writer.write { db in try note.save(db) }
    }

    @discardableResult
    public func delete(_ id: MemoryNote.ID) throws -> Bool {
        try writer.write { db in try MemoryNote.deleteOne(db, key: id) }
    }

    /// The note an agent names by its short or full id, among those it can see.
    public func note(_ reference: String, for projectID: UUID?) throws -> MemoryNote? {
        let reference = reference.trimmingCharacters(in: .whitespaces).lowercased()
        return try notes(for: projectID).first { $0.shortID == reference || $0.id.uuidString.lowercased() == reference }
    }

    /// Every change, for Settings to follow.
    public func changes() -> AsyncValueObservation<[MemoryNote]> {
        ValueObservation.tracking { db in try MemoryNote.order(Column("createdAt")).fetchAll(db) }.values(in: writer)
    }
}
