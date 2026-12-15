import AgentKit
import Foundation
import Store

/// The project's teams of people for agents, as the Team page shows them: `team_board` reads a team — everything,
/// the workload per person, what is stuck or overdue, what nobody has — and `team_assign` and `team_transition`
/// change an issue in the tracker, each call approved by the user. One reading tool with views rather than four:
/// every tool's description is read again at every step of every agent.
public enum TeamTools {
    /// The tracker a team is read and changed through.
    public typealias Tracker = @Sendable (PeopleTeam) throws -> any TeamTracker

    /// The tools for a project with teams; none without.
    public static func tools(teams: [PeopleTeam], tracker: @escaping Tracker, now: @escaping @Sendable () -> Date = { .now }) -> [any Tool] {
        guard !teams.isEmpty else { return [] }
        let finder = TeamFinder(teams: teams, tracker: tracker)
        var tools: [any Tool] = [TeamBoardTool(finder: finder, now: now), TeamAssignTool(finder: finder), TeamTransitionTool(finder: finder)]
        if teams.contains(where: \.isInFlow) { tools.append(TeamFlowTool(teams: teams, tracker: tracker, now: now)) }
        return tools
    }

    /// What `team_board` says of the team's open sprints.
    public static func sprintReport(_ sprints: [TeamSprint], team: PeopleTeam, tracker: String, now: Date = .now, calendar: Calendar = .current) -> String {
        guard !sprints.isEmpty else { return "Team “\(team.name)” has no issues in an open sprint in \(tracker)." }
        var lines: [String] = []
        for sprint in sprints {
            let progress = TeamSprints.progress(of: sprint, now: now, calendar: calendar)
            var head = "Sprint “\(sprint.name)”"
            if let end = sprint.end, let left = progress.daysLeft {
                head += " (ends \(day(end, calendar)), " + (left < 0 ? "\(-left) days past its end" : left == 0 ? "its last day" : "\(left) days left") + ")"
            }
            head += ": \(progress.done) of \(progress.total) done, \(progress.inProgress) in progress, \(progress.toDo) not started"
            if let gone = progress.timeGone { head += "; \(Int((gone * 100).rounded()))% of its time gone" }
            head += progress.behind ? " — behind." : "."
            if !lines.isEmpty { lines.append("") }
            lines.append(head)
            if let goal = sprint.goal { lines.append("Goal: \(goal)") }
            for issue in TeamBoard.sorted(sprint.issues.filter { $0.phase != .done }) {
                lines.append("- \(issue.key) \(issue.summary) [\(issue.status)] · \(issue.assignee?.name ?? "unassigned")")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// What `team_flow` says: each team's queue and work, what it passed on, and where the queue builds up.
    public static func flowReport(_ reading: TeamFlowReading, tracker: String, now: Date = .now, calendar: Calendar = .current) -> String {
        guard !reading.stages.isEmpty else { return "No team has statuses of its own in the flow: set them in Edit Team on the Team page." }
        var lines = ["The flow between teams in \(tracker), in order; the pace is over the last \(reading.days) days."]
        for (index, stage) in reading.stages.enumerated() {
            var parts = ["\(stage.waiting.count) waiting"]
            if let first = stage.waiting.first, let days = first.days(now: now, calendar: calendar) { parts[0] += " (longest \(days) days: \(first.issue.key))" }
            parts.append("\(stage.working.count) in work")
            if let left = stage.left { parts.append("\(left) passed on") }
            if let clear = stage.daysToClear(over: reading.days) {
                parts.append(clear.isInfinite ? "nothing passed on, the queue doesn't move" : "≈ \(Int(clear.rounded(.up))) days to clear the queue")
            }
            lines.append("\(index + 1). \(stage.team.name) — " + parts.joined(separator: ", "))
        }
        lines.append("")
        if let bottleneck = reading.bottleneck(now: now) {
            lines.append("The queue builds up at “\(bottleneck.team.name)”. Longest waiting:")
            for item in bottleneck.waiting.prefix(10) {
                let days = item.days(now: now, calendar: calendar).map { "\($0) days" } ?? "?"
                lines.append("- \(item.issue.key) \(item.issue.summary) [\(item.issue.status)] · waits \(days) · \(item.issue.assignee?.name ?? "unassigned")")
            }
        } else {
            lines.append("Nothing waits for any team.")
        }
        return lines.joined(separator: "\n")
    }

    /// What `team_board` says, apart from the tracker so it is tested alone.
    public static func report(_ issues: [TeamIssue], people: [TeamMember], team: PeopleTeam, tracker: String,
                              view: String, now: Date = .now, calendar: Calendar = .current) -> String {
        let lanes = TeamBoard.lanes(issues, people: people)
        let signals = Dictionary(issues.map { ($0.key, TeamBoard.signals(of: $0, in: team, now: now, calendar: calendar)) }) { a, _ in a }
        let inProgress = issues.filter { $0.phase == .inProgress }.count
        let stuck = issues.filter { signals[$0.key]?.stuckDays != nil }.count
        let overdue = issues.filter { signals[$0.key]?.overdue == true }.count
        let unassigned = issues.filter { $0.assignee == nil }.count
        let overLimit = lanes.filter { $0.member != nil && $0.inProgress > team.workLimit }
        var needs: [String] = []
        if stuck > 0 { needs.append("\(stuck) stuck (in progress \(team.stuckDays)+ days)") }
        if overdue > 0 { needs.append("\(overdue) overdue") }
        if unassigned > 0 { needs.append("\(unassigned) unassigned") }
        if !overLimit.isEmpty { needs.append("\(overLimit.count) \(overLimit.count == 1 ? "person" : "people") over the limit of \(team.workLimit) in progress") }
        var lines = ["Team “\(team.name)” in \(tracker): \(issues.count) open — \(inProgress) in progress, \(issues.count - inProgress) to do. "
                     + (needs.isEmpty ? "Nothing needs a look." : "Needs a look: " + needs.joined(separator: ", ") + ".")]

        func line(_ issue: TeamIssue) -> String {
            var parts = ["\(issue.key) \(issue.summary) [\(issue.status)]"]
            if let priority = issue.priority { parts.append(priority) }
            if let due = issue.due { parts.append("due " + day(due, calendar)) }
            let flags = signals[issue.key] ?? TeamSignals()
            if let days = flags.stuckDays { parts.append("stuck \(days) days") }
            if flags.overdue { parts.append("overdue") }
            if issue.assignee == nil { parts.append("unassigned") } else if view != "everything" { parts.append(issue.assignee!.name) }
            return "- " + parts.joined(separator: " · ")
        }
        func who(_ lane: TeamLane) -> String {
            let toDo = lane.issues.count - lane.inProgress
            let over = lane.member != nil && lane.inProgress > team.workLimit ? " (over the limit of \(team.workLimit))" : ""
            return "\(lane.member?.name ?? "Unassigned") — \(lane.inProgress) in progress\(over), \(toDo) to do"
        }

        switch view {
        case "workload":
            lines += lanes.filter { $0.member != nil }.map(who)
        case "stuck":
            let flagged = issues.filter { signals[$0.key].map { $0.stuckDays != nil || $0.overdue } ?? false }
            lines += flagged.isEmpty ? ["Nothing is stuck or overdue."] : TeamBoard.sorted(flagged).map(line)
        case "unassigned":
            let open = issues.filter { $0.assignee == nil }
            lines += open.isEmpty ? ["Every open issue has someone."] : TeamBoard.sorted(open).map(line)
        default:
            for lane in lanes {
                lines.append("")
                lines.append(who(lane) + ":")
                lines += lane.issues.isEmpty ? ["- nothing open"] : lane.issues.map(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func day(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// The team a call means: the one named, or the only one.
struct TeamFinder: Sendable {
    let teams: [PeopleTeam]
    let tracker: TeamTools.Tracker

    var names: String { teams.map { "“\($0.name)”" }.joined(separator: ", ") }

    func team(_ arguments: JSONValue) -> Result<PeopleTeam, TeamToolProblem> {
        let name = (arguments["team"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if name.isEmpty {
            return teams.count == 1 ? .success(teams[0]) : .failure(TeamToolProblem("Say which team: \(names)."))
        }
        if let team = teams.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return .success(team) }
        return .failure(TeamToolProblem("There is no team “\(name)”. The teams: \(names)."))
    }

    static let teamProperty: JSONValue = .object(["type": .string("string"), "description": .string("The team's name; may be left out when the project has one.")])
}

struct TeamToolProblem: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// `team_board`: a team of people's open issues in the tracker, as the Team page shows them.
struct TeamBoardTool: Tool {
    let finder: TeamFinder
    let now: @Sendable () -> Date

    var spec: ToolSpec {
        ToolSpec(
            name: "team_board",
            description: """
            Reads a team of people's open issues in the project's tracker (\(finder.names)), as the project's Team \
            page shows them. view: everything (default) — each person's issues, in progress first; workload — how \
            much each person has in progress against the team's limit; stuck — issues in progress too long or past \
            their due date; unassigned — issues nobody has; sprint — the open sprints with the team's issues: done \
            against the time gone, what is not done yet. Each issue: key, summary, status, priority, due date and \
            what needs a look.
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "team": TeamFinder.teamProperty,
                    "view": .object(["type": .string("string"), "enum": .array(["everything", "workload", "stuck", "unassigned", "sprint"].map(JSONValue.string))]),
                ]),
            ]),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        switch finder.team(arguments) {
        case .failure(let problem): return ToolResult(problem.message, isError: true)
        case .success(let team):
            do {
                let tracker = try finder.tracker(team)
                if arguments["view"]?.stringValue == "sprint" {
                    guard tracker.hasSprints else { return ToolResult("\(tracker.trackerName) has no sprints here.", isError: true) }
                    return ToolResult(TeamTools.sprintReport(try await tracker.sprints(of: team), team: team, tracker: tracker.trackerName, now: now()))
                }
                let issues = try await tracker.issues(of: team)
                let people = await tracker.people(of: team)
                let view = arguments["view"]?.stringValue ?? "everything"
                return ToolResult(TeamTools.report(issues, people: people, team: team, tracker: tracker.trackerName, view: view, now: now()))
            } catch {
                return ToolResult(error.localizedDescription, isError: true)
            }
        }
    }
}

/// `team_assign`: gives an issue to one of the team's people, or to nobody. Asked of the user every time: it
/// changes the tracker, which other people see.
struct TeamAssignTool: Tool {
    let finder: TeamFinder

    var spec: ToolSpec {
        ToolSpec(
            name: "team_assign",
            description: "Gives an issue in the tracker to a person of the team, by name or email, or to nobody (\"nobody\"). The user approves every change.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "key": .object(["type": .string("string"), "description": .string("The issue, such as OPS-12.")]),
                    "person": .object(["type": .string("string"), "description": .string("The person's name or email, or \"nobody\".")]),
                    "team": TeamFinder.teamProperty,
                ]),
                "required": .array([.string("key"), .string("person")]),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let key = (arguments["key"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        let name = (arguments["person"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !name.isEmpty else { return ToolResult("Give the issue's key and the person.", isError: true) }
        switch finder.team(arguments) {
        case .failure(let problem): return ToolResult(problem.message, isError: true)
        case .success(let team):
            do {
                let tracker = try finder.tracker(team)
                guard tracker.canAssign else { return ToolResult("\(tracker.trackerName) issues can’t be given to someone from AI Studio.", isError: true) }
                if ["nobody", "none", "unassigned"].contains(name.lowercased()) {
                    try await tracker.assign(key, to: nil)
                    return ToolResult("\(key) now has nobody.")
                }
                // The team's people first, then whoever the tracker finds by that name.
                let people = await tracker.people(of: team)
                var found = people.filter { JiraTeam.person($0, matches: name) }
                if found.isEmpty { found = (try? await tracker.people(matching: name, projects: team.projects, known: people)) ?? [] }
                guard found.count == 1, let person = found.first else {
                    return ToolResult(found.isEmpty ? "Nobody is called “\(name)” in the team or the tracker."
                                      : "“\(name)” is several people: \(found.map { person in person.email.map { "\(person.name) <\($0)>" } ?? person.name }.joined(separator: ", ")). Name one.", isError: true)
                }
                try await tracker.assign(key, to: person)
                return ToolResult("\(key) is now \(person.name)’s.")
            } catch {
                return ToolResult(error.localizedDescription, isError: true)
            }
        }
    }
}

/// `team_transition`: moves an issue by one of the moves its tracker offers it. Asked of the user every time.
struct TeamTransitionTool: Tool {
    let finder: TeamFinder

    var spec: ToolSpec {
        ToolSpec(
            name: "team_transition",
            description: "Moves an issue in the tracker to another status by one of the moves it offers, such as “In Progress” or “Done”; a move it doesn't offer answers with those it does. The user approves every change.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "key": .object(["type": .string("string"), "description": .string("The issue, such as OPS-12.")]),
                    "to": .object(["type": .string("string"), "description": .string("The move or the status it leads to.")]),
                    "team": TeamFinder.teamProperty,
                ]),
                "required": .array([.string("key"), .string("to")]),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let key = (arguments["key"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        let to = (arguments["to"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !to.isEmpty else { return ToolResult("Give the issue's key and where it goes.", isError: true) }
        switch finder.team(arguments) {
        case .failure(let problem): return ToolResult(problem.message, isError: true)
        case .success(let team):
            do {
                let tracker = try finder.tracker(team)
                let outcomes = try await tracker.outcomes(of: key)
                guard let outcome = outcomes.first(where: { $0.name.caseInsensitiveCompare(to) == .orderedSame }) else {
                    return ToolResult(outcomes.isEmpty ? "\(key) offers no moves here."
                                      : "\(key) can't go to “\(to)”. Its moves: \(outcomes.map(\.name).joined(separator: ", ")).", isError: true)
                }
                try await tracker.move(key, to: outcome)
                return ToolResult("\(key) moved: \(outcome.name).")
            } catch {
                return ToolResult(error.localizedDescription, isError: true)
            }
        }
    }
}

/// `team_flow`: how issues pass between the project's teams by the tracker's statuses — what waits for each, what
/// each works on and passed on lately — and where the queue builds up.
struct TeamFlowTool: Tool {
    let teams: [PeopleTeam]
    let tracker: TeamTools.Tracker
    let now: @Sendable () -> Date

    var spec: ToolSpec {
        ToolSpec(
            name: "team_flow",
            description: """
            Reads the flow of issues between the project's teams (\(TeamFlow.stages(teams).map(\.name).joined(separator: " → "))) \
            by the tracker's statuses: for each team what waits for it and the longest wait, what it works on, how \
            many it passed on in the last two weeks and the days to clear its queue at that pace; then where the \
            queue builds up, with its longest waiting issues.
            """,
            inputSchema: .object(["type": .string("object"), "properties": .object([:])]),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let first = TeamFlow.stages(teams).first else { return ToolResult("No team has statuses in the flow.", isError: true) }
        do {
            let tracker = try tracker(first)
            return ToolResult(TeamTools.flowReport(try await tracker.flow(teams), tracker: tracker.trackerName, now: now()))
        } catch {
            return ToolResult(error.localizedDescription, isError: true)
        }
    }
}
