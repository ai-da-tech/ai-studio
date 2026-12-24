import Foundation
import GRDB

/// A scenario an agent runs on a schedule — a morning summary of what the user cares about, in their words — or
/// when Shortcuts runs it. Each run's answer lands in the Feed.
public struct Automation: Identifiable, Hashable, Sendable, Codable {
    public enum Trigger: Hashable, Sendable, Codable {
        case once(Date)
        /// At a time of day, on some weekdays (1 = Sunday … 7 = Saturday, as `Calendar` counts); every day when empty.
        case daily(hour: Int, minute: Int, weekdays: Set<Int>)
        /// Again and again, so many minutes after its last run: a command a project repeats — is the build green,
        /// what came into the queue (the user, 2026-12-14).
        case every(minutes: Int)
        /// Only when Shortcuts runs it, or Run Now: Shortcuts' own automations start it on a Focus, a place, a time.
        case shortcut
    }

    public var id: UUID
    public var name: String
    public var trigger: Trigger
    /// The project a run looks at — its tools, host and sources; nil runs it as a chat on this Mac.
    public var projectID: UUID?
    /// The agent's handle, without `@`.
    public var agentID: String
    /// What the agent is asked each time.
    public var prompt: String
    /// Files on this Mac whose text goes with the prompt — a runbook, a checklist in Markdown — read anew at each run,
    /// so the file can change without the automation (the user, 2026-12-16).
    public var files: [String] = []
    public var isEnabled: Bool
    public var createdAt: Date
    /// When it last ran, to know when it is due again and to tell the agent what "since then" is.
    public var lastRunAt: Date?

    public init(id: UUID = UUID(), name: String, trigger: Trigger, projectID: UUID?, agentID: String, prompt: String,
                isEnabled: Bool = true, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.trigger = trigger
        self.projectID = projectID
        self.agentID = agentID
        self.prompt = prompt
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    /// A morning summary on weekdays at 9:00, as the page offers it to start from.
    public static func morningSummary(projectID: UUID?, agentID: String = "default") -> Automation {
        Automation(
            name: "", trigger: .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]), projectID: projectID, agentID: agentID,
            prompt: ""
        )
    }
}

/// One run of an automation and where its answer is.
public struct AutomationRun: Identifiable, Hashable, Sendable, Codable {
    public enum Outcome: String, Hashable, Sendable, Codable {
        /// The task or chat was started; its own status tells the rest.
        case started
        /// It couldn't start, such as with no API key or a project that is gone.
        case failed
        /// Kept for runs written before schedules were all there was.
        case skipped
    }

    public var id: UUID
    public var automationID: UUID
    public var startedAt: Date
    public var outcome: Outcome
    /// What set it off: "Scheduled", "From Shortcuts", "Run now".
    public var reason: String
    public var taskID: UUID?
    public var chatID: UUID?
    public var error: String?

    public init(id: UUID = UUID(), automationID: UUID, startedAt: Date = .now, outcome: Outcome, reason: String,
                taskID: UUID? = nil, chatID: UUID? = nil, error: String? = nil) {
        self.id = id
        self.automationID = automationID
        self.startedAt = startedAt
        self.outcome = outcome
        self.reason = reason
        self.taskID = taskID
        self.chatID = chatID
        self.error = error
    }
}

extension Automation: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "automation"
}

extension Automation {
    /// The most of a file that goes with the prompt.
    public static let attachmentLimit = 200_000

    public var hasInstructions: Bool {
        !files.isEmpty || !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public enum InstructionError: LocalizedError, Equatable {
        case missing, unreadable(String), empty(String), tooLong(String)

        public var errorDescription: String? {
            switch self {
            case .missing: String(localized: "Add an automation description or attach instructions.")
            case .unreadable(let path): String(localized: "The file \(path) couldn’t be read: it may have been moved or deleted.")
            case .empty(let path): String(localized: "The automation file is empty: \(path)")
            case .tooLong(let path): String(localized: "The automation file exceeds \(Automation.attachmentLimit) characters: \(path)")
            }
        }
    }

    /// Read one complete snapshot in attachment order. A partial runbook may omit required steps or constraints.
    public func promptWithFiles(reading read: (String) -> String? = Self.readText) throws -> String {
        guard hasInstructions else { throw InstructionError.missing }
        var sections: [String] = []
        if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { sections.append("Description\n" + prompt) }
        for path in files {
            let name = (path as NSString).lastPathComponent
            guard let content = read(path) else { throw InstructionError.unreadable(path) }
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw InstructionError.empty(path) }
            guard content.count <= Self.attachmentLimit else { throw InstructionError.tooLong(path) }
            sections.append("--- \(name) ---\n\(content)")
        }
        return sections.joined(separator: "\n\n")
    }

    public static func readText(_ path: String) -> String? {
        try? String(contentsOf: URL(filePath: (path as NSString).expandingTildeInPath), encoding: .utf8)
    }
}

extension AutomationRun: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "automationRun"
}

/// The automations and their runs.
public struct AutomationStore: Sendable {
    let writer: any DatabaseWriter

    @discardableResult
    public func add(_ automation: Automation) throws -> Automation {
        try writer.write { db in try automation.insertAndFetch(db) }
    }

    public func update(_ automation: Automation) throws {
        try writer.write { db in try automation.update(db) }
    }

    public func remove(_ id: Automation.ID) throws {
        _ = try writer.write { db in try Automation.deleteOne(db, key: id) }
    }

    public func all() throws -> [Automation] {
        try writer.read { db in try Automation.order(Column("createdAt")).fetchAll(db) }
    }

    /// Keeps a run and marks the automation as run then — a failed run too, so a broken scenario isn't tried
    /// again every minute until its next time.
    public func record(_ run: AutomationRun) throws {
        try writer.write { db in
            try run.insert(db)
            guard var automation = try Automation.fetchOne(db, key: run.automationID) else { return }
            if run.outcome != .skipped {
                automation.lastRunAt = run.startedAt
                if case .once(let date) = automation.trigger, run.startedAt >= date {
                    automation.isEnabled = false
                }
            }
            try automation.update(db)
        }
    }

    public func runs(of id: Automation.ID? = nil, limit: Int = 200) throws -> [AutomationRun] {
        try writer.read { db in try Self.runs(of: id, limit: limit).fetchAll(db) }
    }

    public func changes() -> AsyncValueObservation<[Automation]> {
        ValueObservation.tracking { db in try Automation.order(Column("createdAt")).fetchAll(db) }.values(in: writer)
    }

    /// The latest runs, newest first, now and after every change.
    public func runChanges(limit: Int = 200) -> AsyncValueObservation<[AutomationRun]> {
        ValueObservation.tracking { db in try Self.runs(of: nil, limit: limit).fetchAll(db) }.values(in: writer)
    }

    private static func runs(of id: Automation.ID?, limit: Int) -> QueryInterfaceRequest<AutomationRun> {
        var request = AutomationRun.order(Column("startedAt").desc).limit(limit)
        if let id { request = request.filter(Column("automationID") == id) }
        return request
    }
}

extension Automation.Trigger {
    /// The first scheduled time after `date` — for a repeated one, its interval after it; nil for Shortcuts.
    public func nextDate(after date: Date, calendar: Calendar = .current) -> Date? {
        if case .once(let start) = self { return start > date ? start : nil }
        if case .every(let minutes) = self { return date.addingTimeInterval(Double(max(1, minutes)) * 60) }
        guard case .daily(let hour, let minute, let weekdays) = self else { return nil }
        var date = date
        for _ in 0..<8 {
            guard let next = calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime) else { return nil }
            if weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: next)) { return next }
            date = next
        }
        return nil
    }
}

extension Automation {
    /// Whether its scheduled time has come since it last ran (or since it was made). A time missed while AI Studio
    /// was closed runs once when it next looks, however many were missed.
    public func isDue(now: Date = .now, calendar: Calendar = .current) -> Bool {
        guard isEnabled, let next = trigger.nextDate(after: lastRunAt ?? createdAt, calendar: calendar) else { return false }
        return next <= now
    }
}
