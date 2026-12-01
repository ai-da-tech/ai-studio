import Foundation
import GRDB

/// Work an agent does on its own when something happens: on a schedule, or when new commits land on a
/// branch. Each run is a task in its project — or a chat when it has none — so it goes through the usual flow:
/// approvals, the Inbox, the diff.
public struct Automation: Identifiable, Hashable, Sendable, Codable {
    public enum Trigger: Hashable, Sendable, Codable {
        /// Every so many minutes.
        case every(minutes: Int)
        /// At a time of day, on some weekdays (1 = Sunday … 7 = Saturday, as `Calendar` counts); every day when empty.
        case daily(hour: Int, minute: Int, weekdays: Set<Int>)
        /// New commits on a branch of the project's main repository (its current branch when empty).
        case newCommits(branch: String)
        /// `minutes` before a calendar event starts, of events whose title contains `titleContains` (any when
        /// empty); all-day events are left out.
        case beforeEvent(minutes: Int, titleContains: String)
        /// Only when Shortcuts runs it, or Run Now: Shortcuts' own automations start it on a Focus, a place, a time.
        case shortcut
    }

    public var id: UUID
    public var name: String
    public var trigger: Trigger
    /// The project a run works in; nil runs it as a chat on this Mac.
    public var projectID: UUID?
    /// The agent's handle, without `@`.
    public var agentID: String
    /// What the agent is asked each time; a commit trigger adds the range.
    public var prompt: String
    public var isEnabled: Bool
    /// Runs a day at most.
    public var dailyLimit: Int
    public var createdAt: Date
    /// When it last ran, and the last commit — or calendar event — it saw, to know when it is due again.
    public var lastRunAt: Date?
    public var lastCommit: String?

    public init(id: UUID = UUID(), name: String, trigger: Trigger, projectID: UUID?, agentID: String, prompt: String,
                isEnabled: Bool = true, dailyLimit: Int = 24, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.trigger = trigger
        self.projectID = projectID
        self.agentID = agentID
        self.prompt = prompt
        self.isEnabled = isEnabled
        self.dailyLimit = dailyLimit
        self.createdAt = createdAt
    }

    /// The commit review AI Studio offers ready-made.
    public static func commitReview(projectID: UUID, branch: String = "") -> Automation {
        Automation(
            name: "Review new commits", trigger: .newCommits(branch: branch), projectID: projectID, agentID: "review",
            prompt: "Review the new commits: read their log and diff with git, and point out bugs, risky changes and missing tests. Say plainly if all is fine."
        )
    }
}

/// One run of an automation and where its work is.
public struct AutomationRun: Identifiable, Hashable, Sendable, Codable {
    public enum Outcome: String, Hashable, Sendable, Codable {
        /// The task or chat was started; its own status tells the rest.
        case started
        /// It couldn't start, such as with no API key or a host that didn't answer.
        case failed
        /// The daily limit was reached.
        case skipped
    }

    public var id: UUID
    public var automationID: UUID
    public var startedAt: Date
    public var outcome: Outcome
    /// What set it off, such as "3 new commits on main (a1b2c3d..e4f5a6b)".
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

    /// Keeps a run, and when it started, marks the automation as run then.
    public func record(_ run: AutomationRun, lastCommit: String? = nil) throws {
        try writer.write { db in
            try run.insert(db)
            guard var automation = try Automation.fetchOne(db, key: run.automationID) else { return }
            if run.outcome != .skipped { automation.lastRunAt = run.startedAt }
            if let lastCommit { automation.lastCommit = lastCommit }
            try automation.update(db)
        }
    }

    /// Remembers the commit seen without running, as on the first look at a branch.
    public func saw(_ commit: String, for id: Automation.ID) throws {
        try writer.write { db in
            guard var automation = try Automation.fetchOne(db, key: id) else { return }
            automation.lastCommit = commit
            try automation.update(db)
        }
    }

    /// How many runs started since `date`, for the daily limit.
    public func runCount(of id: Automation.ID, since date: Date) throws -> Int {
        try writer.read { db in
            try AutomationRun.filter(Column("automationID") == id && Column("startedAt") >= date && Column("outcome") == AutomationRun.Outcome.started.rawValue).fetchCount(db)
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
    /// When a schedule is next due after `last` (or after `now` the first time); nil for commit triggers.
    public func nextDate(after last: Date?, now: Date = .now, calendar: Calendar = .current) -> Date? {
        switch self {
        case .every(let minutes):
            guard let last else { return now }
            return last.addingTimeInterval(Double(max(minutes, 1)) * 60)
        case .daily(let hour, let minute, let weekdays):
            // The first matching time after the last run, or after the automation's first look.
            var date = last ?? now.addingTimeInterval(-1)
            for _ in 0..<8 {
                guard let next = calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime) else { return nil }
                if weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: next)) { return next }
                date = next
            }
            return nil
        case .newCommits, .beforeEvent, .shortcut:
            return nil
        }
    }
}

extension Automation {
    /// A calendar event as an event trigger sees it; `key` tells one occurrence of a repeating event from another.
    public struct Upcoming: Sendable, Equatable {
        public let key: String
        public let title: String
        public let start: Date

        public init(key: String, title: String, start: Date) {
            self.key = key
            self.title = title
            self.start = start
        }
    }

    /// The event an event trigger runs for now: the earliest whose time has come (`minutes` before its start, not
    /// yet started more than five minutes ago), whose title fits, other than the one it last ran for. Events seen
    /// after they started — AI Studio opened late — are let go.
    public func dueEvent(in events: [Upcoming], now: Date = .now, runsToday: Int) -> Upcoming? {
        guard isEnabled, case .beforeEvent(let minutes, let titleContains) = trigger, runsToday < dailyLimit else { return nil }
        let filter = titleContains.trimmingCharacters(in: .whitespaces)
        return events
            .filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
            .filter { $0.key != lastCommit && $0.start.addingTimeInterval(-Double(max(minutes, 0)) * 60) <= now && now < $0.start.addingTimeInterval(5 * 60) }
            // Not before the automation was made.
            .filter { $0.start > createdAt }
            .min { $0.start < $1.start }
    }
}

extension Automation {
    public enum Decision: Equatable, Sendable {
        /// Nothing to do now.
        case wait
        /// Time to run; for commits, the branch's head to remember.
        case run(commit: String?)
        /// The first look at a branch: remember its head; the history before it isn't reviewed.
        case remember(commit: String)
    }

    /// Whether to run now, given the runs started today and, for a commit trigger, the branch's head.
    public func decide(now: Date = .now, runsToday: Int, head: String? = nil, calendar: Calendar = .current) -> Decision {
        guard isEnabled else { return .wait }
        switch trigger {
        case .newCommits:
            guard let head else { return .wait }
            guard let lastCommit else { return .remember(commit: head) }
            guard head != lastCommit, runsToday < dailyLimit else { return .wait }
            return .run(commit: head)
        case .every:
            guard let next = trigger.nextDate(after: lastRunAt, now: now, calendar: calendar), next <= now, runsToday < dailyLimit else { return .wait }
            return .run(commit: nil)
        case .beforeEvent, .shortcut:
            // Decided with the calendar's events (`dueEvent`), or only run from outside.
            return .wait
        case .daily:
            // Never run yet: the first time after it was made, not one in the past.
            guard let next = trigger.nextDate(after: lastRunAt ?? createdAt, now: now, calendar: calendar), next <= now, runsToday < dailyLimit else { return .wait }
            return .run(commit: nil)
        }
    }
}
