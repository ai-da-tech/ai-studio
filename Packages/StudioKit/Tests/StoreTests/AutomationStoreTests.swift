import Foundation
import Store
import Testing

private var lisbon: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
    return calendar
}

private func date(_ text: String) -> Date {
    let formatter = DateFormatter()
    formatter.calendar = lisbon
    formatter.timeZone = lisbon.timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text)!
}

@Test func schedulesKnowWhenTheyAreDue() {
    let every = Automation.Trigger.every(minutes: 30)
    #expect(every.nextDate(after: nil, now: date("2026-11-30 10:00")) == date("2026-11-30 10:00"))
    #expect(every.nextDate(after: date("2026-11-30 10:00")) == date("2026-11-30 10:30"))

    // 09:00 on weekdays; 2026-11-28 is a Saturday.
    let mornings = Automation.Trigger.daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])
    #expect(mornings.nextDate(after: date("2026-11-27 09:00"), calendar: lisbon) == date("2026-11-30 09:00"))
    #expect(mornings.nextDate(after: nil, now: date("2026-11-30 08:00"), calendar: lisbon) == date("2026-11-30 09:00"))
    #expect(mornings.nextDate(after: nil, now: date("2026-11-30 09:30"), calendar: lisbon) == date("2026-12-01 09:00"))
    #expect(Automation.Trigger.newCommits(branch: "main").nextDate(after: nil) == nil)
}

@Test func runsAreKeptAndCountedForTheLimit() throws {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/automation-\(UUID().uuidString)"))
    let automation = try database.automations.add(.commitReview(projectID: project.id))
    #expect(automation.agentID == "review" && automation.trigger == .newCommits(branch: ""))

    try database.automations.saw("aaa", for: automation.id)
    let started = AutomationRun(automationID: automation.id, outcome: .started, reason: "2 new commits", taskID: UUID())
    try database.automations.record(started, lastCommit: "bbb")
    try database.automations.record(AutomationRun(automationID: automation.id, outcome: .skipped, reason: "limit"))
    let stored = try #require(try database.automations.all().first)
    #expect(stored.lastCommit == "bbb")
    // SQLite keeps milliseconds.
    #expect(abs((stored.lastRunAt ?? .distantPast).timeIntervalSince(started.startedAt)) < 0.01)
    #expect(try database.automations.runCount(of: automation.id, since: .now.addingTimeInterval(-60)) == 1)
    #expect(try database.automations.runs().map(\.outcome) == [.skipped, .started])

    // A project's automations go with it.
    try database.projects.remove(project.id)
    #expect(try database.automations.all().isEmpty)
}

@Test func automationsDecideWhenToRun() {
    var review = Automation.commitReview(projectID: UUID())
    #expect(review.decide(runsToday: 0, head: nil) == .wait)
    #expect(review.decide(runsToday: 0, head: "aaa") == .remember(commit: "aaa"))
    review.lastCommit = "aaa"
    #expect(review.decide(runsToday: 0, head: "aaa") == .wait)
    #expect(review.decide(runsToday: 0, head: "bbb") == .run(commit: "bbb"))
    #expect(review.decide(runsToday: review.dailyLimit, head: "bbb") == .wait)
    review.isEnabled = false
    #expect(review.decide(runsToday: 0, head: "bbb") == .wait)

    var morning = Automation(name: "Plan the day", trigger: .daily(hour: 9, minute: 0, weekdays: []), projectID: nil, agentID: "default",
                             prompt: "What is on today?", createdAt: date("2026-11-29 20:00"))
    #expect(morning.decide(now: date("2026-11-30 08:59"), runsToday: 0, calendar: lisbon) == .wait)
    #expect(morning.decide(now: date("2026-11-30 09:01"), runsToday: 0, calendar: lisbon) == .run(commit: nil))
    morning.lastRunAt = date("2026-11-30 09:01")
    #expect(morning.decide(now: date("2026-11-30 15:00"), runsToday: 1, calendar: lisbon) == .wait)
}
