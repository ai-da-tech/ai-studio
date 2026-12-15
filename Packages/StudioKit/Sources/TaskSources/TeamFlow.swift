import Foundation
import Store

// MARK: Sprints

/// An open sprint with the team's issues in it, done ones too.
public struct TeamSprint: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let goal: String?
    public let start: Date?
    public let end: Date?
    public let issues: [TeamIssue]

    public init(id: Int, name: String, goal: String? = nil, start: Date? = nil, end: Date? = nil, issues: [TeamIssue]) {
        self.id = id
        self.name = name
        self.goal = goal
        self.start = start
        self.end = end
        self.issues = issues
    }
}

/// How far a sprint has come: its issues by phase, the days left and whether the work keeps up with the time.
public struct SprintProgress: Hashable, Sendable {
    public let total: Int
    public let done: Int
    public let inProgress: Int
    public let toDo: Int
    /// Calendar days to its end: 0 on its last day, below 0 past it.
    public let daysLeft: Int?
    /// The share of its time gone, 0…1.
    public let timeGone: Double?
    /// Less done than the time gone by a quarter, or work not started in its last two days.
    public let behind: Bool

    public var doneShare: Double { total == 0 ? 0 : Double(done) / Double(total) }
}

public enum TeamSprints {
    public static func progress(of sprint: TeamSprint, now: Date = .now, calendar: Calendar = .current) -> SprintProgress {
        let done = sprint.issues.filter { $0.phase == .done }.count
        let inProgress = sprint.issues.filter { $0.phase == .inProgress }.count
        let toDo = sprint.issues.count - done - inProgress
        let daysLeft = sprint.end.map { calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: $0)).day ?? 0 }
        var timeGone: Double?
        if let start = sprint.start, let end = sprint.end, end > start {
            timeGone = min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
        }
        let total = sprint.issues.count
        let share = total == 0 ? 1 : Double(done) / Double(total)
        let lagging = (timeGone ?? 0) >= 0.5 && share + 0.25 < (timeGone ?? 0)
        let unstarted = (daysLeft ?? .max) <= 2 && toDo > 0
        return SprintProgress(total: total, done: done, inProgress: inProgress, toDo: toDo, daysLeft: daysLeft, timeGone: timeGone,
                              behind: lagging || unstarted)
    }

    /// The open sprints the issues are in, each with its issues, the earliest ending first. Jira gives an issue's
    /// sprints as a list; an issue carried over sits in its closed ones too — only open sprints count.
    static func sprints(_ issues: [(TeamIssue, [[String: Any]])]) -> [TeamSprint] {
        var found: [Int: (sprint: [String: Any], issues: [TeamIssue])] = [:]
        for (issue, sprints) in issues {
            for sprint in sprints where (sprint["state"] as? String)?.lowercased() == "active" {
                guard let id = sprint["id"] as? Int else { continue }
                found[id, default: (sprint, [])].issues.append(issue)
            }
        }
        return found.map { id, entry in
            TeamSprint(id: id, name: entry.sprint["name"] as? String ?? "Sprint \(id)",
                       goal: (entry.sprint["goal"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 },
                       start: (entry.sprint["startDate"] as? String).flatMap(date), end: (entry.sprint["endDate"] as? String).flatMap(date),
                       issues: entry.issues)
        }
        .sorted { ($0.end ?? .distantFuture, $0.id) < ($1.end ?? .distantFuture, $1.id) }
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text) ?? JiraTeam.date(text)
    }
}

// MARK: Flow between teams

/// An issue in a team's part of the flow, and since when it is there.
public struct FlowIssue: Identifiable, Hashable, Sendable {
    public let issue: TeamIssue
    /// When it came into the team's statuses — from another team's, or from outside the flow.
    public let since: Date?
    public var id: String { issue.key }

    public init(issue: TeamIssue, since: Date?) {
        self.issue = issue
        self.since = since
    }

    public func days(now: Date = .now, calendar: Calendar = .current) -> Int? {
        since.map { calendar.dateComponents([.day], from: $0, to: now).day ?? 0 }
    }
}

/// One team's part of the flow: what waits for it, what it works on, and how much it passed on lately.
public struct FlowStage: Identifiable, Hashable, Sendable {
    public let team: PeopleTeam
    /// The longest waiting first.
    public let waiting: [FlowIssue]
    public let working: [FlowIssue]
    /// Issues that left its statuses in the last `TeamFlowReading.days`; nil when the tracker didn't say.
    public let left: Int?
    public var id: UUID { team.id }

    public init(team: PeopleTeam, waiting: [FlowIssue], working: [FlowIssue], left: Int?) {
        self.team = team
        self.waiting = waiting
        self.working = working
        self.left = left
    }

    /// Days to clear what waits at the pace of the last days: nil when nothing waits, infinity when nothing left.
    public func daysToClear(over days: Int) -> Double? {
        guard !waiting.isEmpty else { return nil }
        guard let left, left > 0 else { return left == nil ? nil : .infinity }
        return Double(waiting.count) / (Double(left) / Double(days))
    }
}

/// The flow between the project's teams as the tracker has it now.
public struct TeamFlowReading: Hashable, Sendable {
    public let stages: [FlowStage]
    /// The days the pace is counted over.
    public let days: Int

    public init(stages: [FlowStage], days: Int) {
        self.stages = stages
        self.days = days
    }

    /// Where the queue builds up: the stage that takes longest to clear what waits for it at its pace; among those
    /// that passed nothing on, the one with most waiting; then the longest wait.
    public func bottleneck(now: Date = .now) -> FlowStage? {
        let waiting = stages.filter { !$0.waiting.isEmpty }
        return waiting.max { a, b in
            let clear = { (stage: FlowStage) in stage.daysToClear(over: days) ?? 0 }
            if clear(a) != clear(b) { return clear(a) < clear(b) }
            if a.waiting.count != b.waiting.count { return a.waiting.count < b.waiting.count }
            return (a.waiting.first?.days(now: now) ?? 0) < (b.waiting.first?.days(now: now) ?? 0)
        }
    }
}

/// A status change from an issue's history.
public struct StatusChange: Hashable, Sendable {
    public let date: Date
    public let from: String
    public let to: String

    public init(date: Date, from: String, to: String) {
        self.date = date
        self.from = from
        self.to = to
    }
}

/// The flow's queries and arithmetic, apart from the tracker so they are tested alone.
public enum TeamFlow {
    /// The pace is counted over two weeks: one is too few for a team that releases weekly.
    public static let days = 14

    /// The teams with a part in the flow, in the project's order.
    public static func stages(_ teams: [PeopleTeam]) -> [PeopleTeam] { teams.filter(\.isInFlow) }

    /// The issues in any team's statuses, open, in the teams' projects when they name any.
    public static func query(_ teams: [PeopleTeam]) -> String? {
        let statuses = unique(stages(teams).flatMap { $0.waitStatuses + $0.workStatuses })
        guard !statuses.isEmpty else { return nil }
        return "status in (\(statuses.map(TeamBoard.quoted).joined(separator: ", ")))\(projects(teams)) AND statusCategory != Done ORDER BY updated DESC"
    }

    /// The issues that were in the team's statuses in the last days and are not now: what it passed on.
    public static func leftQuery(_ team: PeopleTeam, of teams: [PeopleTeam], days: Int = days) -> String? {
        let statuses = unique(team.waitStatuses + team.workStatuses)
        guard !statuses.isEmpty else { return nil }
        let list = statuses.map(TeamBoard.quoted).joined(separator: ", ")
        return "status was in (\(list)) after -\(days)d AND status not in (\(list))\(projects(teams))"
    }

    static func projects(_ teams: [PeopleTeam]) -> String {
        let keys = unique(teams.flatMap(\.projects))
        return keys.isEmpty ? "" : " AND project in (\(keys.map(TeamBoard.quoted).joined(separator: ", ")))"
    }

    public static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// When the issue came into these statuses for the last time: the last change into them from outside them, or
    /// its creation when it was made in them.
    public static func entered(_ statuses: [String], changes: [StatusChange], created: Date?) -> Date? {
        let names = Set(statuses.map { $0.lowercased() })
        let into = changes.filter { names.contains($0.to.lowercased()) && !names.contains($0.from.lowercased()) }.max { $0.date < $1.date }
        return into?.date ?? created
    }

    /// Each issue goes to the first team whose statuses hold its status; the longest there first.
    public static func reading(_ issues: [(issue: TeamIssue, changes: [StatusChange], created: Date?)], teams: [PeopleTeam],
                               left: [UUID: Int], days: Int = days) -> TeamFlowReading {
        let stages = stages(teams)
        var waiting: [UUID: [FlowIssue]] = [:], working: [UUID: [FlowIssue]] = [:]
        for entry in issues {
            let status = entry.issue.status.lowercased()
            guard let team = stages.first(where: { ($0.waitStatuses + $0.workStatuses).contains { $0.lowercased() == status } }) else { continue }
            let item = FlowIssue(issue: entry.issue, since: entered(team.waitStatuses + team.workStatuses, changes: entry.changes, created: entry.created))
            if team.waitStatuses.contains(where: { $0.lowercased() == status }) { waiting[team.id, default: []].append(item) }
            else { working[team.id, default: []].append(item) }
        }
        let longest: ([FlowIssue]) -> [FlowIssue] = { $0.sorted { ($0.since ?? .distantFuture) < ($1.since ?? .distantFuture) } }
        return TeamFlowReading(stages: stages.map { team in
            FlowStage(team: team, waiting: longest(waiting[team.id] ?? []), working: longest(working[team.id] ?? []), left: left[team.id])
        }, days: days)
    }
}
