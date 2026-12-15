import Foundation

/// A team of people the project follows in its tracker — developers, analysts, QA — as opposed to its agents
/// (`Project.team`). Whose it is comes from three places at once: people picked by hand, the tracker's groups, and
/// the issues whose team field names it; the Team page shows what they all have open, and what nobody has yet in
/// the team's projects.
public struct PeopleTeam: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    /// The project's Jira source the team is read and changed through: its site and account.
    public var sourceID: UUID?
    /// People picked by hand.
    public var members: [TeamMember]
    /// Jira groups whose members are in the team, by name.
    public var groups: [String]
    /// Issues whose team field has this value are the team's, whoever has them.
    public var teamField: TeamFieldMatch?
    /// Jira projects whose unassigned issues the team is to pick up, by key.
    public var projects: [String]
    /// An issue in progress longer than this, in days, is stuck.
    public var stuckDays: Int
    /// More issues in progress than this on one person is too many.
    public var workLimit: Int
    /// The team's part of the flow between teams (analysts → developers → review → QA), by the tracker's statuses:
    /// those in which an issue waits for the team, and those in which the team works on it. The flow goes in the
    /// order of the project's teams.
    public var waitStatuses: [String]
    public var workStatuses: [String]

    public init(id: UUID = UUID(), name: String, sourceID: UUID? = nil, members: [TeamMember] = [], groups: [String] = [],
                teamField: TeamFieldMatch? = nil, projects: [String] = [], stuckDays: Int = 5, workLimit: Int = 3,
                waitStatuses: [String] = [], workStatuses: [String] = []) {
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.members = members
        self.groups = groups
        self.teamField = teamField
        self.projects = projects
        self.stuckDays = stuckDays
        self.workLimit = workLimit
        self.waitStatuses = waitStatuses
        self.workStatuses = workStatuses
    }

    /// Teams saved before the flow have no statuses.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        sourceID = try container.decodeIfPresent(UUID.self, forKey: .sourceID)
        members = try container.decode([TeamMember].self, forKey: .members)
        groups = try container.decode([String].self, forKey: .groups)
        teamField = try container.decodeIfPresent(TeamFieldMatch.self, forKey: .teamField)
        projects = try container.decode([String].self, forKey: .projects)
        stuckDays = try container.decode(Int.self, forKey: .stuckDays)
        workLimit = try container.decode(Int.self, forKey: .workLimit)
        waitStatuses = try container.decodeIfPresent([String].self, forKey: .waitStatuses) ?? []
        workStatuses = try container.decodeIfPresent([String].self, forKey: .workStatuses) ?? []
    }

    /// Whether the team has a part in the flow between teams.
    public var isInFlow: Bool { !waitStatuses.isEmpty || !workStatuses.isEmpty }

    /// Whether it says whose issues it follows at all.
    public var isEmpty: Bool { members.isEmpty && groups.isEmpty && teamField == nil && projects.isEmpty }
}

/// A person in the tracker: Jira's account id and the name it shows.
public struct TeamMember: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    public var email: String?

    public init(id: String, name: String, email: String? = nil) {
        self.id = id
        self.name = name
        self.email = email
    }
}

/// A team field and its value as JQL compares them: `"Team[Team]"` and the team's id, or a custom field's name
/// and the option chosen in it.
public struct TeamFieldMatch: Hashable, Sendable, Codable {
    public var field: String
    public var value: String

    public init(field: String = "Team[Team]", value: String) {
        self.field = field
        self.value = value
    }
}
