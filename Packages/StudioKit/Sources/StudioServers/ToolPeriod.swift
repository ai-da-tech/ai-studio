import Foundation
import MCP

/// The span of time a call asks about, read the same way by every built-in server — APM, databases, Kubernetes,
/// GitLab, GitHub (the user, 2026-12-17: errors, slow queries and status, each for a period). `since` and `until` are
/// each an ISO 8601 time or day (`2026-12-17T09:00:00Z`, `2026-12-17 09:00`, `2026-12-17`), a span back from now
/// (`30s`, `15m`, `2h`, `1d`, `1w`), `now`, `today` or `yesterday`. `since` alone runs to now; `until` alone looks
/// back the default span from it; neither is the default span up to now.
public struct ToolPeriod: Sendable, Equatable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    public struct Problem: Error, LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }

    /// Whether `date` falls in it.
    public func contains(_ date: Date) -> Bool { date >= start && date <= end }

    /// "2026-12-17T09:00:00Z … 2026-12-17T10:00:00Z", as answers name the period they cover.
    public var description: String { Self.iso(start) + " … " + Self.iso(end) }

    /// For answers: `{"since": …, "until": …}`.
    public var json: [String: Any] { ["since": Self.iso(start), "until": Self.iso(end)] }

    public static func iso(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon).timeZone(separator: .omitted))
            .replacingOccurrences(of: "+0000", with: "Z")
    }

    /// Milliseconds since 1970, as Elasticsearch, Jaeger (microseconds: × 1000) and Kubernetes' clients take them.
    public var startMilliseconds: Int64 { Int64((start.timeIntervalSince1970 * 1000).rounded()) }
    public var endMilliseconds: Int64 { Int64((end.timeIntervalSince1970 * 1000).rounded()) }

    /// The period a call's `since` and `until` name; `fallback` back from now when neither is given.
    public static func parse(since: String?, until: String?, default fallback: TimeInterval = 3600, now: Date = .now) throws -> ToolPeriod {
        let since = since?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let until = until?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let end = try until.map { try time($0, now: now, endOfDay: true) } ?? now
        let start = try since.map { try time($0, now: now, endOfDay: false) } ?? end.addingTimeInterval(-fallback)
        guard start < end else {
            throw Problem(message: "The period is empty: since (\(iso(start))) must come before until (\(iso(end))).")
        }
        return ToolPeriod(start: start, end: end)
    }

    /// From a call's arguments: `since` and `until` as text.
    public static func parse(_ arguments: [String: Value]?, default fallback: TimeInterval = 3600, now: Date = .now) throws -> ToolPeriod {
        try parse(since: arguments?["since"]?.stringValue, until: arguments?["until"]?.stringValue, default: fallback, now: now)
    }

    /// The two properties every tool that reads a period takes, for its input schema.
    public static func schema(default fallback: String = "the last hour") -> [String: Value] {
        [
            "since": .object(["type": "string", "description": .string("Start of the period: an ISO 8601 time or day (2026-12-17T09:00:00Z, 2026-12-17), or a span back from now (15m, 2h, 1d, 1w), today or yesterday. Default: \(fallback).")]),
            "until": .object(["type": "string", "description": "End of the period, in the same forms; now when empty."]),
        ]
    }

    /// One end of a period. A bare day is its start for `since`, its end for `until`.
    static func time(_ text: String, now: Date, endOfDay: Bool) throws -> Date {
        let lower = text.lowercased()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        switch lower {
        case "now": return now
        case "today":
            let day = calendar.startOfDay(for: now)
            return endOfDay ? min(now, day.addingTimeInterval(86_400)) : day
        case "yesterday":
            let day = calendar.startOfDay(for: now).addingTimeInterval(-86_400)
            return endOfDay ? day.addingTimeInterval(86_400) : day
        default:
            break
        }
        if let span = span(lower) { return now.addingTimeInterval(-span) }
        if let date = date(text) { return date }
        if let day = day(text) {
            return endOfDay ? day.addingTimeInterval(86_400) : day
        }
        throw Problem(message: "Can't read \"\(text)\" as a time: give an ISO 8601 time (2026-12-17T09:00:00Z), a day (2026-12-17), a span back from now (15m, 2h, 1d, 1w), now, today or yesterday.")
    }

    /// "90s", "15m", "15 min", "2h", "1d", "1w", "-2h": seconds back from now.
    static func span(_ text: String) -> TimeInterval? {
        let trimmed = text.hasPrefix("-") ? String(text.dropFirst()) : text
        guard let match = trimmed.wholeMatch(of: /(\d+(?:\.\d+)?)\s*(s|sec|secs|seconds?|m|min|mins|minutes?|h|hr|hrs|hours?|d|days?|w|weeks?)/),
              let amount = Double(match.output.1) else { return nil }
        let unit: TimeInterval = switch match.output.2.first {
        case "s": 1
        case "m": 60
        case "h": 3600
        case "d": 86_400
        default: 604_800
        }
        return amount * unit
    }

    /// An ISO 8601 time, with or without seconds, fractions or a zone (local time without one), `T` or a space.
    static func date(_ text: String) -> Date? {
        let normal = text.replacingOccurrences(of: " ", with: "T")
        for withFraction in [false, true] {
            if let date = try? Date(normal, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: withFraction)) { return date }
        }
        // Without a zone: this Mac's.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss.SSS"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: normal) { return date }
        }
        return nil
    }

    /// "2026-12-17": its midnight, this Mac's time.
    static func day(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
