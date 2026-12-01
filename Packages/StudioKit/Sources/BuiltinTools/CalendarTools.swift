import AgentKit
import EventKit
import Foundation

/// An event as the tools show it.
public struct CalendarEvent: Sendable, Equatable {
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let calendar: String
    public let location: String?
    /// EventKit's id of this occurrence, with its start: a repeating event's occurrences share the item's id.
    public var id: String = ""
    public var notes: String?
    /// Who else is invited, by name or address.
    public var attendees: [String] = []

    public init(title: String, start: Date, end: Date, isAllDay: Bool = false, calendar: String, location: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.calendar = calendar
        self.location = location
    }
}

/// A reminder not done yet.
public struct Reminder: Sendable, Equatable {
    public let id: String
    public let title: String
    public let due: Date?
    public let list: String
    public let notes: String?

    public init(id: String, title: String, due: Date? = nil, list: String, notes: String? = nil) {
        self.id = id
        self.title = title
        self.due = due
        self.list = list
        self.notes = notes
    }
}

/// The Calendar and Reminders the tools work on; EventKit in the app, a fake in tests.
public protocol CalendarStore: Sendable {
    func events(from start: Date, to end: Date) async throws -> [CalendarEvent]
    func addEvent(title: String, start: Date, end: Date, isAllDay: Bool, location: String?, notes: String?) async throws -> CalendarEvent
    func reminders(list: String?) async throws -> [Reminder]
    func addReminder(title: String, due: Date?, list: String?, notes: String?) async throws -> Reminder
    func complete(reminder id: String) async throws -> Reminder
}

/// Agents' tools for the user's calendar and reminders: reading them, adding events and reminders, ticking a
/// reminder off. Adding and ticking go through the permission gate.
public struct CalendarTools: Sendable {
    let store: any CalendarStore
    let calendar: Calendar

    public init(store: any CalendarStore = EventKitStore(), calendar: Calendar = .current) {
        self.store = store
        self.calendar = calendar
    }

    public var all: [any Tool] {
        [CalendarEventsTool(tools: self), CreateEventTool(tools: self), RemindersTool(tools: self), CreateReminderTool(tools: self), CompleteReminderTool(tools: self)]
    }

    /// `2026-11-30`, `2026-11-30T14:30` or `2026-11-30 14:30` in the user's time zone, or ISO 8601 with a zone;
    /// `today` and `tomorrow` too. Whether a time was given.
    func date(_ text: String) -> (date: Date, hasTime: Bool)? {
        let text = text.trimmingCharacters(in: .whitespaces)
        let today = calendar.startOfDay(for: .now)
        switch text.lowercased() {
        case "today": return (today, false)
        case "tomorrow": return (calendar.date(byAdding: .day, value: 1, to: today)!, false)
        default: break
        }
        if let date = try? Date(text, strategy: .iso8601) { return (date, true) }
        for (format, hasTime) in [("yyyy-MM-dd'T'HH:mm", true), ("yyyy-MM-dd HH:mm", true), ("yyyy-MM-dd'T'HH:mm:ss", true), ("yyyy-MM-dd", false)] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return (date, hasTime) }
        }
        return nil
    }

    func describe(_ date: Date, withTime: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = withTime ? "EEE yyyy-MM-dd HH:mm" : "EEE yyyy-MM-dd"
        return formatter.string(from: date)
    }

    func line(_ event: CalendarEvent) -> String {
        let time = event.isAllDay ? describe(event.start, withTime: false) + " all day"
            : describe(event.start) + "–" + describe(event.end).suffix(5)
        return "\(time)  \(event.title)  [\(event.calendar)]" + (event.location.map { $0.isEmpty ? "" : " @ \($0)" } ?? "")
    }

    func line(_ reminder: Reminder) -> String {
        "\(reminder.id)  \(reminder.title)  [\(reminder.list)]" + (reminder.due.map { "  due " + describe($0) } ?? "")
    }
}

private func properties(_ fields: [(String, String, String)], required: [String]) -> JSONValue {
    schema(fields.map { (name: $0.0, type: $0.1, description: $0.2) }, required: required)
}

private struct CalendarEventsTool: Tool {
    let tools: CalendarTools
    var spec: ToolSpec {
        ToolSpec(
            name: "calendar_events",
            description: "List the user's calendar events from a day for some days, in their time zone (\(tools.calendar.timeZone.identifier)).",
            inputSchema: properties([("from", "string", "The first day, such as 2026-11-30, today or tomorrow; today when left out."),
                                     ("days", "integer", "How many days; 1 when left out, at most 60.")], required: []),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let from = try arguments.optionalString("from").map { text in
            guard let found = tools.date(text) else { throw ToolFailure("“\(text)” isn’t a date such as 2026-11-30.") }
            return tools.calendar.startOfDay(for: found.date)
        } ?? tools.calendar.startOfDay(for: .now)
        let days = min(max(arguments.optionalInt("days") ?? 1, 1), 60)
        let to = tools.calendar.date(byAdding: .day, value: days, to: from)!
        let events = try await tools.store.events(from: from, to: to).sorted { $0.start < $1.start }
        guard !events.isEmpty else { return ToolResult("No events from \(tools.describe(from, withTime: false)) for \(days) day\(days == 1 ? "" : "s").") }
        return ToolResult(events.map(tools.line).joined(separator: "\n"))
    }
}

private struct CreateEventTool: Tool {
    let tools: CalendarTools
    var spec: ToolSpec {
        ToolSpec(
            name: "create_event",
            description: "Add an event to the user's default calendar. Times are in their time zone (\(tools.calendar.timeZone.identifier)) unless given with one.",
            inputSchema: properties([("title", "string", "What it is."),
                                     ("start", "string", "When it starts: 2026-11-30T14:30, or a day such as 2026-11-30 for an all-day event."),
                                     ("minutes", "integer", "How long; 60 when left out."),
                                     ("location", "string", "Where."), ("notes", "string", "Anything to note.")], required: ["title", "start"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let title = try arguments.string("title")
        let text = try arguments.string("start")
        guard let start = tools.date(text) else { throw ToolFailure("“\(text)” isn’t a time such as 2026-11-30T14:30.") }
        let end = start.hasTime
            ? start.date.addingTimeInterval(Double(min(max(arguments.optionalInt("minutes") ?? 60, 1), 7 * 24 * 60)) * 60)
            : tools.calendar.date(byAdding: .day, value: 1, to: start.date)!
        let event = try await tools.store.addEvent(title: title, start: start.date, end: end, isAllDay: !start.hasTime,
                                                   location: arguments.optionalString("location"), notes: arguments.optionalString("notes"))
        return ToolResult("Added: " + tools.line(event))
    }
}

private struct RemindersTool: Tool {
    let tools: CalendarTools
    var spec: ToolSpec {
        ToolSpec(
            name: "reminders",
            description: "List the user's reminders not done yet, each with its id.",
            inputSchema: properties([("list", "string", "Only this list; all of them when left out.")], required: []),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let reminders = try await tools.store.reminders(list: arguments.optionalString("list"))
        guard !reminders.isEmpty else { return ToolResult("No reminders to do.") }
        return ToolResult(truncated(reminders.map(tools.line).joined(separator: "\n"), limit: 20_000))
    }
}

private struct CreateReminderTool: Tool {
    let tools: CalendarTools
    var spec: ToolSpec {
        ToolSpec(
            name: "create_reminder",
            description: "Add a reminder for the user, in their default list unless another is named.",
            inputSchema: properties([("title", "string", "What to do."), ("due", "string", "When: 2026-11-30 or 2026-11-30T09:00."),
                                     ("list", "string", "The list's name."), ("notes", "string", "Anything to note.")], required: ["title"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let title = try arguments.string("title")
        var due: Date?
        if let text = arguments.optionalString("due") {
            guard let found = tools.date(text) else { throw ToolFailure("“\(text)” isn’t a date such as 2026-11-30.") }
            due = found.date
        }
        let reminder = try await tools.store.addReminder(title: title, due: due, list: arguments.optionalString("list"), notes: arguments.optionalString("notes"))
        return ToolResult("Added: " + tools.line(reminder))
    }
}

private struct CompleteReminderTool: Tool {
    let tools: CalendarTools
    var spec: ToolSpec {
        ToolSpec(
            name: "complete_reminder",
            description: "Mark one of the user's reminders done, by the id the reminders tool gives.",
            inputSchema: properties([("id", "string", "The reminder's id.")], required: ["id"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let reminder = try await tools.store.complete(reminder: try arguments.string("id"))
        return ToolResult("Done: \(reminder.title)")
    }
}

/// The user's Calendar and Reminders through EventKit, asking for access the first time each is used.
public final class EventKitStore: CalendarStore, @unchecked Sendable {
    // EKEventStore isn't Sendable; every use goes through this lock.
    private let store = EKEventStore()
    private let lock = NSLock()

    public init() {}

    private func access(_ type: EKEntityType) async throws {
        let status = EKEventStore.authorizationStatus(for: type)
        if status == .fullAccess { return }
        let granted = type == .event ? try await store.requestFullAccessToEvents() : try await store.requestFullAccessToReminders()
        guard granted else {
            throw ToolFailure(type == .event
                ? "AI Studio may not read the calendar: allow it in System Settings → Privacy & Security → Calendars."
                : "AI Studio may not read reminders: allow it in System Settings → Privacy & Security → Reminders.")
        }
    }

    public func events(from start: Date, to end: Date) async throws -> [CalendarEvent] {
        try await access(.event)
        return lock.withLock {
            store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil)).map(Self.event)
        }
    }

    public func addEvent(title: String, start: Date, end: Date, isAllDay: Bool, location: String?, notes: String?) async throws -> CalendarEvent {
        try await access(.event)
        return try lock.withLock {
            let event = EKEvent(eventStore: store)
            event.title = title
            event.startDate = start
            event.endDate = end
            event.isAllDay = isAllDay
            event.location = location
            event.notes = notes
            guard let calendar = store.defaultCalendarForNewEvents else { throw ToolFailure("There is no calendar to add events to.") }
            event.calendar = calendar
            try store.save(event, span: .thisEvent)
            return Self.event(event)
        }
    }

    public func reminders(list: String?) async throws -> [Reminder] {
        try await access(.reminder)
        let calendars = try lock.withLock { try list.map { [try reminderList($0)] } }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        // Turned into values in the callback: EventKit's objects can't cross.
        let found: [Reminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: ($0 ?? []).map(Self.reminder)) }
        }
        return found.sorted { ($0.due ?? .distantFuture, $0.title) < ($1.due ?? .distantFuture, $1.title) }
    }

    public func addReminder(title: String, due: Date?, list: String?, notes: String?) async throws -> Reminder {
        try await access(.reminder)
        return try lock.withLock {
            let reminder = EKReminder(eventStore: store)
            reminder.title = title
            reminder.notes = notes
            if let due {
                reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            }
            guard let calendar = try list.map(reminderList) ?? store.defaultCalendarForNewReminders() else { throw ToolFailure("There is no reminders list to add to.") }
            reminder.calendar = calendar
            try store.save(reminder, commit: true)
            return Self.reminder(reminder)
        }
    }

    public func complete(reminder id: String) async throws -> Reminder {
        try await access(.reminder)
        return try lock.withLock {
            let found = store.calendarItem(withIdentifier: id) as? EKReminder
                ?? store.calendarItems(withExternalIdentifier: id).compactMap { $0 as? EKReminder }.first
            guard let reminder = found else { throw ToolFailure("No reminder \(id). The reminders tool lists them with their ids.") }
            reminder.isCompleted = true
            try store.save(reminder, commit: true)
            return Self.reminder(reminder)
        }
    }

    private func reminderList(_ name: String) throws -> EKCalendar {
        guard let list = store.calendars(for: .reminder).first(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ToolFailure("No reminders list “\(name)”. Lists: \(store.calendars(for: .reminder).map(\.title).joined(separator: ", ")).")
        }
        return list
    }

    private static func event(_ event: EKEvent) -> CalendarEvent {
        var found = CalendarEvent(title: event.title ?? "", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                                  calendar: event.calendar?.title ?? "", location: event.location)
        found.id = "\(event.calendarItemIdentifier)@\(Int(event.startDate.timeIntervalSince1970))"
        found.notes = event.notes
        found.attendees = (event.attendees ?? []).compactMap { $0.name ?? $0.url.absoluteString.replacingOccurrences(of: "mailto:", with: "") }
        return found
    }

    private static func reminder(_ reminder: EKReminder) -> Reminder {
        Reminder(id: reminder.calendarItemIdentifier, title: reminder.title ?? "",
                 due: reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) },
                 list: reminder.calendar?.title ?? "", notes: reminder.notes)
    }
}
