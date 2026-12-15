import Foundation
import MCPKit
import Secrets
import Store

/// What the Team page reads and changes in a tracker: a team's open issues and its people, and an issue moved,
/// given to someone, commented on. Jira's does it all through its REST API with groups, a team field and priorities;
/// every other source does it through its own reader and writer (`SourceTeam`).
public protocol TeamTracker: Sendable {
    /// The tracker's name, as the page says where issues come from.
    var trackerName: String { get }
    /// Whether teams are also made of the tracker's groups, a team field and priorities set here — Jira's.
    var hasGroups: Bool { get }
    var hasTeamField: Bool { get }
    var hasPriorities: Bool { get }
    /// Whether issues can be given to someone here.
    var canAssign: Bool { get }

    func issues(of team: PeopleTeam, limit: Int) async throws -> [TeamIssue]
    func people(matching query: String, projects: [String], known: [TeamMember]) async throws -> [TeamMember]
    func recentPeople(in projects: [String]) async throws -> [TeamMember]
    func groups(matching query: String) async throws -> [String]
    func people(of team: PeopleTeam) async -> [TeamMember]
    func outcomes(of key: String) async throws -> [TrackerOutcome]
    func move(_ key: String, to outcome: TrackerOutcome) async throws
    func assign(_ key: String, to person: TeamMember?) async throws
    func priorities() async throws -> [String]
    func setPriority(_ key: String, to name: String) async throws
    func comment(_ key: String, _ markdown: String) async throws
    func item(_ key: String) async throws -> SourceItem?
    /// Whether it has sprints and a flow of statuses between teams — Jira's.
    var hasSprints: Bool { get }
    /// The open sprints with the team's issues.
    func sprints(of team: PeopleTeam) async throws -> [TeamSprint]
    /// The flow between the teams: what waits for each and what each passed on lately.
    func flow(_ teams: [PeopleTeam]) async throws -> TeamFlowReading
    /// The statuses issues of the projects go through, or of all projects when none are named.
    func statuses(in projects: [String]) async throws -> [String]
}

extension TeamTracker {
    public func issues(of team: PeopleTeam) async throws -> [TeamIssue] { try await issues(of: team, limit: 500) }
    public var hasSprints: Bool { false }
    public func sprints(of team: PeopleTeam) async throws -> [TeamSprint] { [] }
    public func flow(_ teams: [PeopleTeam]) async throws -> TeamFlowReading {
        throw TaskSourceError("The flow between teams is read from Jira's statuses; \(trackerName) has none here.")
    }
    public func statuses(in projects: [String]) async throws -> [String] { [] }
}

extension JiraTeam: TeamTracker {
    public var trackerName: String { "Jira" }
    public var hasGroups: Bool { true }
    public var hasTeamField: Bool { true }
    public var hasPriorities: Bool { true }
    public var canAssign: Bool { true }
    public var hasSprints: Bool { true }
}

public enum TeamTrackers {
    /// Whether a source's items can be a team's issues: issues and board items, not reviews or failing CI.
    public static func follows(_ source: TaskSourceConfig) -> Bool {
        switch source.kind {
        case .githubPullRequests, .githubFailingCI, .gitlabMergeRequests: false
        default: true
        }
    }

    /// The tracker a team is read and changed through: its source's.
    public static func tracker(
        for source: TaskSourceConfig, vault: any SecretVault = KeychainVault(),
        transport: @escaping HTTPTransport = urlSessionTransport, mcpServers: [MCPServerConfig] = []
    ) throws -> any TeamTracker {
        if case .jira = source.kind { return try JiraTeam.for(source, vault: vault, transport: transport, mcpServers: mcpServers) }
        guard follows(source) else { throw TaskSourceError("A team follows issues: pick a source of issues, not of reviews or CI.") }
        // Every open item of the source, whoever has it: the team picks its own out.
        var all = source
        all.assignee = nil
        let reader = try TaskSourceSync.reader(for: all, vault: vault, transport: transport, atlassianMCP: nil, mcpServers: mcpServers)
        let writer = try TaskSourceReport.writer(for: source, vault: vault, transport: transport, mcpServers: mcpServers)
        return SourceTeam(trackerName: source.tracker, reader: reader, writer: writer)
    }
}

/// A team in any tracker but Jira, through the source's reader and writer: its open items, whoever has them, make
/// the lanes; people are those who have them and those the tracker offers as assignees.
struct SourceTeam: TeamTracker {
    let trackerName: String
    let reader: any ItemReader
    let writer: (any ItemWriter)?

    var hasGroups: Bool { false }
    var hasTeamField: Bool { false }
    var hasPriorities: Bool { writer?.hasPriorities ?? false }
    var canAssign: Bool { writer?.canAssign ?? false }

    /// The source's open items as issues: the team's people's, and those nobody has — in its projects, where it
    /// names some.
    func issues(of team: PeopleTeam, limit: Int) async throws -> [TeamIssue] {
        let people = Set(team.members.map(\.id))
        return try await reader.open().prefix(limit).compactMap { item in
            let issue = Self.issue(item)
            if let assignee = issue.assignee { return people.contains(assignee.id) ? issue : nil }
            return Self.isIn(issue.project, team.projects) ? issue : nil
        }
    }

    /// Whether a project is among those named, any case; every project is when none are.
    static func isIn(_ project: String, _ projects: [String]) -> Bool {
        projects.isEmpty || projects.contains { $0.caseInsensitiveCompare(project) == .orderedSame }
    }

    static func issue(_ item: SourceItem) -> TeamIssue {
        TeamIssue(key: item.reference, summary: item.title, status: item.state ?? (item.isOpen ? "Open" : "Closed"),
                  phase: item.phase ?? (item.isOpen ? .toDo : .done), assignee: item.assignee, priority: item.priority,
                  project: project(of: item.reference), updated: item.updated,
                  // When work began where the tracker says; else its last change, so "stuck" reads as untouched that long.
                  phaseSince: item.phase == .inProgress ? item.started ?? item.updated : nil, due: item.due,
                  url: URL(string: item.url) ?? URL(string: "about:blank")!)
    }

    /// `group/app` of `group/app#12`; the key's letters of `OPS-12`.
    static func project(of reference: String) -> String {
        if let mark = reference.lastIndex(where: { $0 == "#" || $0 == "!" }) { return String(reference[..<mark]) }
        if let dash = reference.lastIndex(of: "-") { return String(reference[..<dash]) }
        return ""
    }

    func people(matching query: String, projects: [String], known: [TeamMember]) async throws -> [TeamMember] {
        let text = query.trimmingCharacters(in: .whitespaces)
        var found = known.filter { JiraTeam.person($0, matches: text) }
        for person in (try? await recentPeople(in: projects)) ?? [] where JiraTeam.person(person, matches: text) && !found.contains(where: { $0.id == person.id }) {
            found.append(person)
        }
        if let writer, writer.canAssign, let reference = try? await reader.open().first?.reference {
            for spelling in JiraTeam.spellings(of: text) {
                for person in (try? await writer.assignees(of: reference, matching: spelling)) ?? [] where !found.contains(where: { $0.id == person.id }) {
                    found.append(TeamMember(id: person.id, name: person.name, email: person.email))
                }
            }
        }
        return found
    }

    /// Those who have the source's open items, most first, then those the tracker offers as assignees.
    func recentPeople(in projects: [String]) async throws -> [TeamMember] {
        let items = try await reader.open().filter { Self.isIn(Self.project(of: $0.reference), projects) }
        var counts: [String: (person: TeamMember, count: Int)] = [:]
        for item in items { if let person = item.assignee { counts[person.id, default: (person, 0)].count += 1 } }
        var people = counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.person.name < $1.person.name }.map(\.person)
        if let writer, writer.canAssign, let reference = items.first?.reference {
            for person in (try? await writer.assignees(of: reference, matching: "")) ?? [] where !people.contains(where: { $0.id == person.id }) {
                people.append(TeamMember(id: person.id, name: person.name, email: person.email))
            }
        }
        return people
    }

    func groups(matching query: String) async throws -> [String] { [] }
    func people(of team: PeopleTeam) async -> [TeamMember] { team.members }

    func outcomes(of key: String) async throws -> [TrackerOutcome] {
        try await writer?.outcomes(of: key) ?? []
    }

    func move(_ key: String, to outcome: TrackerOutcome) async throws {
        guard let writer else { throw TaskSourceError("\(trackerName) items can’t be moved from AI Studio.") }
        try await writer.report(key, comment: "", outcome: outcome)
    }

    func assign(_ key: String, to person: TeamMember?) async throws {
        guard let writer else { throw TaskSourceError("\(trackerName) items can’t be reassigned from AI Studio.") }
        try await writer.assign(key, to: person.map { TrackerPerson(id: $0.id, name: $0.name, email: $0.email) })
    }

    /// The tracker's priorities, as an open item of the source offers them.
    func priorities() async throws -> [String] {
        guard let writer, writer.hasPriorities, let reference = try await reader.open().first?.reference else { return [] }
        return try await writer.priorities(of: reference)
    }

    func setPriority(_ key: String, to name: String) async throws {
        guard let writer else { throw TaskSourceError("Priorities of \(trackerName) items aren’t set from AI Studio.") }
        try await writer.setPriority(key, to: name)
    }

    func comment(_ key: String, _ markdown: String) async throws {
        guard let writer else { throw TaskSourceError("\(trackerName) items can’t be commented on from AI Studio.") }
        try await writer.report(key, comment: markdown, outcome: nil)
    }

    func item(_ key: String) async throws -> SourceItem? {
        try await reader.current(key)
    }
}
