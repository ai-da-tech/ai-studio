import Foundation
import GRDB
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

@Test func oneTimeAutomationCatchesUpAndStopsEvenOnFailure() throws {
    let store = try StudioDatabase().automations
    let start = date("2026-11-30 09:00")
    let draft = Automation(name: "Once", trigger: .once(start), projectID: nil, agentID: "default",
                           prompt: "Check", createdAt: start.addingTimeInterval(-3600))
    let saved = try store.add(draft)
    #expect(!saved.isDue(now: start.addingTimeInterval(-1)))
    #expect(saved.isDue(now: start))
    #expect(saved.isDue(now: start.addingTimeInterval(3600)))
    try store.record(AutomationRun(automationID: saved.id, startedAt: start, outcome: .failed, reason: "Scheduled"))
    var finished = try #require(try store.all().first)
    #expect(!finished.isEnabled)
    finished.isEnabled = true
    #expect(!finished.isDue(now: start.addingTimeInterval(86400)))
    finished.trigger = .once(start.addingTimeInterval(3600))
    #expect(finished.isDue(now: start.addingTimeInterval(3600)))
}

@Test func schedulesKnowTheirNextTime() {
    // 09:00 on weekdays; 2026-11-28 is a Saturday.
    let mornings = Automation.Trigger.daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])
    #expect(mornings.nextDate(after: date("2026-11-27 09:00"), calendar: lisbon) == date("2026-11-30 09:00"))
    #expect(mornings.nextDate(after: date("2026-11-30 08:00"), calendar: lisbon) == date("2026-11-30 09:00"))
    #expect(mornings.nextDate(after: date("2026-11-30 09:30"), calendar: lisbon) == date("2026-12-01 09:00"))
    #expect(Automation.Trigger.daily(hour: 18, minute: 30, weekdays: []).nextDate(after: date("2026-11-28 19:00"), calendar: lisbon) == date("2026-11-29 18:30"))
    #expect(Automation.Trigger.shortcut.nextDate(after: date("2026-11-30 08:00")) == nil)
}

@Test func aScenarioIsDueOnceItsTimeHasCome() {
    var morning = Automation(name: "Morning", trigger: .daily(hour: 9, minute: 0, weekdays: []), projectID: nil, agentID: "default",
                             prompt: "What changed overnight?", createdAt: date("2026-11-29 20:00"))
    #expect(!morning.isDue(now: date("2026-11-30 08:59"), calendar: lisbon))
    #expect(morning.isDue(now: date("2026-11-30 09:01"), calendar: lisbon))
    morning.lastRunAt = date("2026-11-30 09:01")
    #expect(!morning.isDue(now: date("2026-11-30 15:00"), calendar: lisbon))
    // AI Studio closed for days: one run when it next looks, not one for each morning missed.
    #expect(morning.isDue(now: date("2026-12-03 11:00"), calendar: lisbon))
    morning.lastRunAt = date("2026-12-03 11:00")
    #expect(!morning.isDue(now: date("2026-12-03 23:00"), calendar: lisbon))
    // Made after today's time: not run for a morning before it existed.
    let late = Automation(name: "Late", trigger: .daily(hour: 9, minute: 0, weekdays: []), projectID: nil, agentID: "default",
                          prompt: "p", createdAt: date("2026-11-30 10:00"))
    #expect(!late.isDue(now: date("2026-11-30 12:00"), calendar: lisbon))
    morning.isEnabled = false
    #expect(!morning.isDue(now: date("2026-12-10 11:00"), calendar: lisbon))
    let shortcut = Automation(name: "S", trigger: .shortcut, projectID: nil, agentID: "default", prompt: "p", createdAt: date("2026-11-29 20:00"))
    #expect(!shortcut.isDue(now: date("2026-12-10 11:00"), calendar: lisbon))
}

@Test func runsAreKept() throws {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/automation-\(UUID().uuidString)"))
    var summary = Automation.morningSummary(projectID: project.id)
    summary.name = "Cluster"
    summary.prompt = "What fell over in the cluster overnight?"
    let automation = try database.automations.add(summary)
    #expect(automation.trigger == .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]))

    let started = AutomationRun(automationID: automation.id, outcome: .started, reason: "Scheduled", taskID: UUID())
    try database.automations.record(started)
    let failed = AutomationRun(automationID: automation.id, startedAt: .now.addingTimeInterval(1), outcome: .failed, reason: "Scheduled", error: "No key")
    try database.automations.record(failed)
    let stored = try #require(try database.automations.all().first)
    // A failed run counts as run too, so it isn't tried every minute; SQLite keeps milliseconds.
    #expect(abs((stored.lastRunAt ?? .distantPast).timeIntervalSince(failed.startedAt)) < 0.01)
    #expect(try database.automations.runs().map(\.outcome) == [.failed, .started])
    try database.automations.add(Automation(name: "S", trigger: .shortcut, projectID: nil, agentID: "default", prompt: "p"))
    #expect(try database.automations.all().map(\.trigger).last == .shortcut)

    // A project's automations go with it.
    try database.projects.remove(project.id)
    #expect(try database.automations.all().map(\.name) == ["S"])
}

@Test func commitAndCalendarAutomationsAreLetGo() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    _ = try StudioDatabase(url: url)
    // Back to the table as it was before the migration, with automations of every old kind.
    let old = try DatabaseQueue(path: url.path)
    try old.write { db in
        try db.execute(sql: """
            DELETE FROM grdb_migrations WHERE identifier = 'v21: automations on a schedule';
            ALTER TABLE automation ADD COLUMN dailyLimit INTEGER NOT NULL DEFAULT 24;
            ALTER TABLE automation ADD COLUMN lastCommit TEXT;
            INSERT INTO automation (id, name, "trigger", agentID, prompt, isEnabled, createdAt, dailyLimit, lastCommit) VALUES
              (randomblob(16), 'morning', '{"daily":{"hour":9,"minute":0,"weekdays":[2]}}', 'default', 'p', 1, '2026-11-23 15:00:00.000', 1, NULL),
              (randomblob(16), 'focus', '{"shortcut":{}}', 'default', 'p', 1, '2026-11-23 15:00:01.000', 24, NULL),
              (randomblob(16), 'review', '{"newCommits":{"branch":"main"}}', 'review', 'p', 1, '2026-11-23 15:00:02.000', 24, 'abc'),
              (randomblob(16), 'standup', '{"beforeEvent":{"minutes":10,"titleContains":""}}', 'default', 'p', 1, '2026-11-23 15:00:03.000', 24, NULL),
              (randomblob(16), 'often', '{"every":{"minutes":30}}', 'default', 'p', 1, '2026-11-23 15:00:04.000', 24, NULL);
            """)
    }
    try old.close()
    let kept = try StudioDatabase(url: url).automations.all()
    #expect(kept.map(\.name) == ["morning", "focus"])
    #expect(kept.map(\.trigger) == [.daily(hour: 9, minute: 0, weekdays: [2]), .shortcut])
}

@Test func aRepeatedOneIsDueItsIntervalAfterTheLastRun() {
    let hourly = Automation.Trigger.every(minutes: 60)
    #expect(hourly.nextDate(after: date("2026-12-14 10:10"), calendar: lisbon) == date("2026-12-14 11:10"))
    var build = Automation(name: "Build", trigger: .every(minutes: 30), projectID: nil, agentID: "default", prompt: "Is the build green?",
                           createdAt: date("2026-12-14 10:00"))
    #expect(!build.isDue(now: date("2026-12-14 10:29"), calendar: lisbon))
    #expect(build.isDue(now: date("2026-12-14 10:30"), calendar: lisbon))
    build.lastRunAt = date("2026-12-14 10:31")
    #expect(!build.isDue(now: date("2026-12-14 11:00"), calendar: lisbon))
    #expect(build.isDue(now: date("2026-12-14 11:01"), calendar: lisbon))
    // Closed overnight: one run when it next looks, then its interval again.
    #expect(build.isDue(now: date("2026-12-15 09:00"), calendar: lisbon))
    build.lastRunAt = date("2026-12-15 09:00")
    #expect(!build.isDue(now: date("2026-12-15 09:20"), calendar: lisbon))
    // Kept and read back as it was.
    let kept = try? JSONDecoder().decode(Automation.Trigger.self, from: JSONEncoder().encode(hourly))
    #expect(kept == hourly)
}

@Test func serverJobsAreKept() throws {
    let database = try StudioDatabase()
    var job = ServerJob(name: "Release 2.0", projectID: nil, server: "staging", login: SSHLogin(user: "deploy", port: 2222), folder: "~/app",
                        runAt: date("2026-12-15 03:00"), deploy: "./deploy.sh 2.0", check: "curl -fsS localhost/health", rollback: "./deploy.sh 1.9",
                        createdAt: date("2026-12-14 12:00"))
    job.preflight = "git ls-remote origin HEAD"
    job.release = GitLabRelease(profile: "demo", target: "new", previous: "old")
    try database.serverJobs.save(job)
    #expect(try database.serverJobs.all() == [job])
    job.release = nil
    job.timing = .weekly(days: [1, 3, 5], zone: "Europe/Moscow")
    job.credentialFile = "api-token"
    try database.serverJobs.save(job)
    #expect(try database.serverJobs.all() == [job])
    job.state = "rolledBack"
    job.scheduler = "systemd"
    job.log = "rolled back"
    try database.serverJobs.save(job)
    let kept = try #require(try database.serverJobs.all().first)
    #expect(kept.state == "rolledBack" && kept.scheduler == "systemd" && kept.login?.port == 2222)
    try database.serverJobs.remove(job.id)
    #expect(try database.serverJobs.all().isEmpty)
}

/// A runbook in Markdown goes with the prompt. Never submit partial instructions.
@Test func attachedFilesGoWithThePrompt() throws {
    var check = Automation(name: "Check", trigger: .shortcut, projectID: nil, agentID: "default", prompt: "Summarize each domain.")
    check.files = ["/docs/runbook.md", "/gone/old.md"]
    let text = try check.promptWithFiles { $0 == "/docs/runbook.md" ? "# Runbook\n- k8s\n- APM" : "Format" }
    #expect(text == "Description\nSummarize each domain.\n\n--- runbook.md ---\n# Runbook\n- k8s\n- APM\n\n--- old.md ---\nFormat")
    #expect(throws: Automation.InstructionError.unreadable("/gone/old.md")) {
        try check.promptWithFiles { $0 == "/docs/runbook.md" ? "Read me" : nil }
    }
    #expect(throws: Automation.InstructionError.empty("/docs/runbook.md")) {
        try check.promptWithFiles { _ in " \n" }
    }
    #expect(throws: Automation.InstructionError.tooLong("/docs/runbook.md")) {
        try check.promptWithFiles { _ in String(repeating: "x", count: Automation.attachmentLimit + 1) }
    }

    let database = try StudioDatabase()
    try database.automations.add(check)
    #expect(try database.automations.all().first?.files == ["/docs/runbook.md", "/gone/old.md"])
}

@Test func reservingAServerJobSurvivesALostReplyAndRejectsDuplicateSubmission() throws {
    let store = try StudioDatabase().serverJobs
    let job = ServerJob(name: "demo", projectID: nil, server: "test", folder: "~", runAt: .now, deploy: "true")
    try store.reserve(job)
    #expect(throws: (any Error).self) { try store.reserve(job) }
    #expect(try store.all().map(\.state) == ["scheduling"])
}
