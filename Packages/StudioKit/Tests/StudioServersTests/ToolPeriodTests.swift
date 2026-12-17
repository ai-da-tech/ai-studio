import Foundation
@testable import StudioServers
import Testing

@Suite struct ToolPeriodTests {
    let now = Date(timeIntervalSince1970: 1_797_500_000) // 2026-12-17T10:53:20Z

    @Test func spansBackFromNow() throws {
        let hour = try ToolPeriod.parse(since: "1h", until: nil, now: now)
        #expect(hour.start == now.addingTimeInterval(-3600) && hour.end == now)
        #expect(try ToolPeriod.parse(since: "15m", until: "5m", now: now).duration == 600)
        #expect(try ToolPeriod.parse(since: "2 days", until: nil, now: now).duration == 172_800)
        #expect(try ToolPeriod.parse(since: "1w", until: "now", now: now).duration == 604_800)
        // Neither: the default back from now.
        #expect(try ToolPeriod.parse(since: nil, until: "", default: 900, now: now).start == now.addingTimeInterval(-900))
    }

    @Test func timesAndDays() throws {
        let given = try ToolPeriod.parse(since: "2026-12-17T09:00:00Z", until: "2026-12-17T10:00:00Z", now: now)
        #expect(given.duration == 3600)
        #expect(ToolPeriod.iso(given.start) == "2026-12-17T09:00:00Z")
        let fraction = try ToolPeriod.parse(since: "2026-12-17T09:00:00.250Z", until: nil, now: now)
        #expect(fraction.start.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) == 0.25)
        // A day is its whole day: from its midnight to the next.
        let day = try ToolPeriod.parse(since: "2026-12-16", until: "2026-12-16", now: now)
        #expect(day.duration == 86_400)
        let yesterday = try ToolPeriod.parse(since: "yesterday", until: "yesterday", now: now)
        #expect(yesterday.duration == 86_400 && yesterday.end <= now)
    }

    @Test func nonsenseAndEmptyPeriodsSayWhy() {
        #expect(throws: ToolPeriod.Problem.self) { try ToolPeriod.parse(since: "last tuesday", until: nil, now: now) }
        #expect(throws: ToolPeriod.Problem.self) { try ToolPeriod.parse(since: "1h", until: "2h", now: now) }
    }
}
