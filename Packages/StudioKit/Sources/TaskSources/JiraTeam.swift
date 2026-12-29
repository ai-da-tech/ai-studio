import Foundation
import MCPKit
import Secrets
import Store

/// An issue as the Team page shows it: whose it is, where it stands and since when.
public struct TeamIssue: Identifiable, Hashable, Sendable {
    public let key: String
    public let summary: String
    public let status: String
    public let phase: TrackerPhase?
    public let assignee: TeamMember?
    public let priority: String?
    public let type: String?
    public let project: String
    public let updated: Date?
    /// When it came into its status category — into progress, for one in progress.
    public let phaseSince: Date?
    public let due: Date?
    public let url: URL
    public var id: String { key }

    public func matchesTeamSearch(_ search: String) -> Bool {
        let fields = [key, summary, status, assignee?.name ?? ""]
        return search.split(separator: " ").allSatisfy { word in
            fields.contains { $0.localizedCaseInsensitiveContains(String(word)) }
        }
    }

    public init(key: String, summary: String, status: String, phase: TrackerPhase?, assignee: TeamMember?, priority: String? = nil,
                type: String? = nil, project: String = "", updated: Date? = nil, phaseSince: Date? = nil, due: Date? = nil, url: URL) {
        self.key = key
        self.summary = summary
        self.status = status
        self.phase = phase
        self.assignee = assignee
        self.priority = priority
        self.type = type
        self.project = project
        self.updated = updated
        self.phaseSince = phaseSince
        self.due = due
        self.url = url
    }
}

/// What needs a look on an issue.
public struct TeamSignals: Hashable, Sendable {
    /// Days in progress, past the team's limit.
    public var stuckDays: Int?
    public var overdue = false
    public var unassigned = false

    public var isEmpty: Bool { stuckDays == nil && !overdue && !unassigned }
}

/// A person's row on the Team page, or the row of issues nobody has.
public struct TeamLane: Identifiable, Hashable, Sendable {
    /// Nil for the unassigned ones.
    public let member: TeamMember?
    public let issues: [TeamIssue]
    public var id: String { member?.id ?? "" }
    public var inProgress: Int { issues.filter { $0.phase == .inProgress }.count }
}

/// The team's query, signals and rows, apart from the tracker so they are tested alone.
public enum TeamBoard {
    /// JQL for what the team has open: its people's issues, its groups', those its team field names, and the
    /// unassigned ones in its projects.
    public static func query(_ team: PeopleTeam) -> String? {
        whose(team).map { "\($0) AND statusCategory != Done ORDER BY updated DESC" }
    }

    /// JQL for the team's issues, open or not: its people's, its groups', its team field's, its projects' unassigned.
    static func whose(_ team: PeopleTeam) -> String? {
        var whose: [String] = []
        if !team.members.isEmpty { whose.append("assignee in (\(team.members.map { quoted($0.id) }.joined(separator: ", ")))") }
        whose += team.groups.map { "assignee in membersOf(\(quoted($0)))" }
        if let field = team.teamField, !field.value.trimmingCharacters(in: .whitespaces).isEmpty {
            let name = field.field.trimmingCharacters(in: .whitespaces)
            whose.append("\(name.contains(" ") || name.contains("[") ? quoted(name) : name) = \(quoted(field.value))")
        }
        if !team.projects.isEmpty {
            whose.append("(project in (\(team.projects.map(quoted).joined(separator: ", "))) AND assignee is EMPTY)")
        }
        guard !whose.isEmpty else { return nil }
        return "(\(whose.joined(separator: " OR ")))"
    }

    static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func signals(of issue: TeamIssue, in team: PeopleTeam, now: Date = .now, calendar: Calendar = .current) -> TeamSignals {
        var signals = TeamSignals()
        signals.unassigned = issue.assignee == nil
        if issue.phase == .inProgress, let since = issue.phaseSince {
            let days = calendar.dateComponents([.day], from: since, to: now).day ?? 0
            if days >= team.stuckDays { signals.stuckDays = days }
        }
        if let due = issue.due, calendar.startOfDay(for: due) < calendar.startOfDay(for: now) { signals.overdue = true }
        return signals
    }

    /// The unassigned row first when there are any, then every person: the team's own — those with nothing open
    /// too — in the order given, then those its team field brought in, by name.
    public static func lanes(_ issues: [TeamIssue], people: [TeamMember]) -> [TeamLane] {
        var lanes: [TeamLane] = []
        let unassigned = issues.filter { $0.assignee == nil }
        if !unassigned.isEmpty { lanes.append(TeamLane(member: nil, issues: sorted(unassigned))) }
        var seen = Set<String>()
        for person in people where seen.insert(person.id).inserted {
            lanes.append(TeamLane(member: person, issues: sorted(issues.filter { $0.assignee?.id == person.id })))
        }
        let others = Dictionary(issues.compactMap { $0.assignee }.filter { !seen.contains($0.id) }.map { ($0.id, $0) }) { a, _ in a }
        for person in others.values.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            lanes.append(TeamLane(member: person, issues: sorted(issues.filter { $0.assignee?.id == person.id })))
        }
        return lanes
    }

    /// In progress first, then to do; the latest change first within each.
    static func sorted(_ issues: [TeamIssue]) -> [TeamIssue] {
        issues.sorted { a, b in
            let rank = { (issue: TeamIssue) in issue.phase == .inProgress ? 0 : issue.phase == .toDo ? 1 : 2 }
            return (rank(a), -(a.updated?.timeIntervalSince1970 ?? 0)) < (rank(b), -(b.updated?.timeIntervalSince1970 ?? 0))
        }
    }

    /// The moves every chosen issue offers, by name, for changing them together.
    public static func sharedOutcomes(_ outcomes: [[TrackerOutcome]]) -> [String] {
        guard let first = outcomes.first else { return [] }
        return first.map(\.name).filter { name in outcomes.allSatisfy { $0.contains { $0.name == name } } }
    }
}

/// A team's issues and people in Jira, and the changes the Team page makes there: assign, move, priority,
/// comment — over the REST API with the project's Jira source's account.
public struct JiraTeam: Sendable {
    let site: URL
    let client: JSONClient
    let issues: JiraIssues

    public init(site: String, email: String, token: String, transport: @escaping HTTPTransport = urlSessionTransport) throws {
        self.site = try JiraIssues.siteURL(site)
        let credentials = Data("\(email):\(token)".utf8).base64EncodedString()
        client = JSONClient(base: self.site, headers: ["Authorization": "Basic \(credentials)"], transport: transport, name: "Jira") { status in
            status == 401 || status == 403 ? " Check the email and the Jira API token." : ""
        }
        issues = try JiraIssues(site: site, email: email, token: token, jql: "", transport: transport)
    }

    /// Through a Jira source of the project, with its token — its own or its Atlassian MCP server's.
    public static func `for`(_ source: TaskSourceConfig, vault: any SecretVault = KeychainVault(),
                             transport: @escaping HTTPTransport = urlSessionTransport, mcpServers: [MCPServerConfig] = []) throws -> JiraTeam {
        guard case .jira(let site, let email, _) = source.kind else { throw TaskSourceError("A team is read through a Jira source.") }
        let own = ((try? vault.read(TaskSourceSync.jiraTokenAccount(site: site, email: email))) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        guard let token = own ?? TaskSourceSync.mcpJiraToken(site: site, email: email, in: mcpServers, vault: vault) else {
            throw TaskSourceError("Add the Jira API token for \(email) in Edit Project.")
        }
        return try JiraTeam(site: site, email: email, token: token, transport: transport)
    }

    static let fields = "summary,status,assignee,priority,issuetype,project,updated,statuscategorychangedate,duedate"

    /// The team's open issues, up to `limit`.
    public func issues(of team: PeopleTeam, limit: Int = 500) async throws -> [TeamIssue] {
        guard let jql = TeamBoard.query(team) else { return [] }
        var found: [TeamIssue] = []
        var token: String?
        repeat {
            var query = [URLQueryItem(name: "jql", value: jql), URLQueryItem(name: "fields", value: Self.fields),
                         URLQueryItem(name: "maxResults", value: "100")]
            if let token { query.append(URLQueryItem(name: "nextPageToken", value: token)) }
            let page = try await client.get("rest/api/3/search/jql", query: query) as? [String: Any]
            found += (page?["issues"] as? [[String: Any]] ?? []).compactMap(issue)
            token = page?["isLast"] as? Bool == true ? nil : page?["nextPageToken"] as? String
        } while token != nil && found.count < limit
        return found
    }

    func issue(_ issue: [String: Any]) -> TeamIssue? {
        Self.issue(issue, site: site)
    }

    static func issue(_ issue: [String: Any], site: URL) -> TeamIssue? {
        guard let key = issue["key"] as? String, let fields = issue["fields"] as? [String: Any], let summary = fields["summary"] as? String else { return nil }
        let status = fields["status"] as? [String: Any]
        let category = (status?["statusCategory"] as? [String: Any])?["key"] as? String
        let assignee = (fields["assignee"] as? [String: Any]).flatMap(Self.person)
        return TeamIssue(
            key: key, summary: summary, status: status?["name"] as? String ?? "",
            phase: category.flatMap { ["new": .toDo, "indeterminate": .inProgress, "done": .done][$0] },
            assignee: assignee, priority: (fields["priority"] as? [String: Any])?["name"] as? String,
            type: (fields["issuetype"] as? [String: Any])?["name"] as? String,
            project: (fields["project"] as? [String: Any])?["key"] as? String ?? "",
            updated: (fields["updated"] as? String).flatMap(Self.date), phaseSince: (fields["statuscategorychangedate"] as? String).flatMap(Self.date),
            due: (fields["duedate"] as? String).flatMap(Self.day), url: site.appending(path: "browse/\(key)"))
    }

    static func person(_ user: [String: Any]) -> TeamMember? {
        guard user["active"] as? Bool != false, let id = user["accountId"] as? String, let name = user["displayName"] as? String else { return nil }
        return TeamMember(id: id, name: name, email: user["emailAddress"] as? String)
    }

    static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return formatter.date(from: text)
    }

    static func day(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }

    // MARK: People

    /// People of the site by part of a name or email.
    /// People found by part of their name or email — Jira's own search matches only the start of a word, and a
    /// Latin "smirnov" never found "Смирнов" (the user, 2026-12-14) — so also those who may be given the projects'
    /// issues, and `known` people, matched by any part, in Latin or Cyrillic.
    public func people(matching query: String, projects: [String] = [], known: [TeamMember] = []) async throws -> [TeamMember] {
        let text = query.trimmingCharacters(in: .whitespaces)
        var found = known.filter { Self.person($0, matches: text) }
        var problem: Error?
        var searches = [("rest/api/3/user/search", [URLQueryItem(name: "query", value: text)])]
        for variant in Self.spellings(of: text) where variant != text {
            searches.append(("rest/api/3/user/search", [URLQueryItem(name: "query", value: variant)]))
        }
        if !projects.isEmpty {
            searches.append(("rest/api/3/user/assignable/multiProjectSearch",
                             [URLQueryItem(name: "query", value: text), URLQueryItem(name: "projectKeys", value: projects.joined(separator: ","))]))
        }
        for (path, query) in searches {
            do {
                let list = try await client.get(path, query: query + [URLQueryItem(name: "maxResults", value: "20")]) as? [[String: Any]] ?? []
                // Apps and bots have no email and an account type of their own.
                for person in list.filter({ ($0["accountType"] as? String ?? "atlassian") == "atlassian" }).compactMap(Self.person)
                where !found.contains(where: { $0.id == person.id }) {
                    found.append(person)
                }
            } catch {
                problem = problem ?? error
            }
        }
        if found.isEmpty, let problem { throw problem }
        return found
    }

    /// The people on the projects' issues of the last two months — who has them and who opened them — most often
    /// seen first: those a team is made of, to be picked without typing.
    public func recentPeople(in projects: [String]) async throws -> [TeamMember] {
        let scope = projects.isEmpty ? "" : "project in (\(projects.joined(separator: ", "))) AND "
        var counts: [String: (person: TeamMember, count: Int)] = [:]
        var token: String?
        var pages = 0
        repeat {
            var query = [URLQueryItem(name: "jql", value: scope + "updated >= -60d ORDER BY updated DESC"),
                         URLQueryItem(name: "fields", value: "assignee,reporter"), URLQueryItem(name: "maxResults", value: "100")]
            if let token { query.append(URLQueryItem(name: "nextPageToken", value: token)) }
            let page = try await client.get("rest/api/3/search/jql", query: query) as? [String: Any]
            for issue in page?["issues"] as? [[String: Any]] ?? [] {
                let fields = issue["fields"] as? [String: Any]
                for key in ["assignee", "reporter"] {
                    guard let person = (fields?[key] as? [String: Any]).flatMap(Self.person) else { continue }
                    counts[person.id, default: (person, 0)].count += key == "assignee" ? 2 : 1
                }
            }
            token = page?["isLast"] as? Bool == true ? nil : page?["nextPageToken"] as? String
            pages += 1
        } while token != nil && pages < 3
        return counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.person.name < $1.person.name }.map(\.person)
    }

    /// The query as written and in the other alphabet: "smirnov" and "смирнов".
    static func spellings(of text: String) -> [String] {
        var all = [text]
        for transform in [StringTransform.latinToCyrillic, StringTransform.toLatin] {
            if let other = text.applyingTransform(transform, reverse: false), !all.contains(other) { all.append(other) }
        }
        return all
    }

    /// Whether any part of the person's name or email holds the query, in either alphabet, any case.
    public static func person(_ person: TeamMember, matches query: String) -> Bool {
        let wanted = spellings(of: query.lowercased()).map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
        let haystack = [person.name, person.email ?? "", person.name.applyingTransform(.toLatin, reverse: false) ?? ""]
            .joined(separator: " ").lowercased().folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return wanted.contains { !$0.isEmpty && haystack.contains($0) }
    }

    /// Groups by part of their name.
    public func groups(matching query: String) async throws -> [String] {
        let found = try await client.get("rest/api/3/groups/picker", query: [
            URLQueryItem(name: "query", value: query.trimmingCharacters(in: .whitespaces)), URLQueryItem(name: "maxResults", value: "20"),
        ]) as? [String: Any]
        return (found?["groups"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /// A group's people, the active ones.
    public func members(of group: String) async throws -> [TeamMember] {
        var people: [TeamMember] = []
        var start = 0
        while true {
            let page = try await client.get("rest/api/3/group/member", query: [
                URLQueryItem(name: "groupname", value: group), URLQueryItem(name: "startAt", value: "\(start)"),
                URLQueryItem(name: "maxResults", value: "50"),
            ]) as? [String: Any]
            let values = page?["values"] as? [[String: Any]] ?? []
            people += values.compactMap(Self.person)
            start += values.count
            if values.isEmpty || page?["isLast"] as? Bool != false || start >= 500 { break }
        }
        return people
    }

    /// The team's people: those picked by hand, then its groups' — each once.
    public func people(of team: PeopleTeam) async -> [TeamMember] {
        var people = team.members
        for group in team.groups {
            for person in (try? await members(of: group)) ?? [] where !people.contains(where: { $0.id == person.id }) { people.append(person) }
        }
        return people
    }

    // MARK: Changes

    public func outcomes(of key: String) async throws -> [TrackerOutcome] {
        let found = try await client.get("rest/api/3/issue/\(key)/transitions") as? [String: Any]
        return (found?["transitions"] as? [[String: Any]] ?? []).compactMap { transition in
            guard let id = transition["id"] as? String, let name = transition["name"] as? String else { return nil }
            let to = transition["to"] as? [String: Any]
            let toName = to?["name"] as? String
            let category = (to?["statusCategory"] as? [String: Any])?["key"] as? String
            return TrackerOutcome(id: id, name: toName.map { $0 == name ? name : "\(name) → \($0)" } ?? name, isDone: category == "done")
        }
    }

    public func move(_ key: String, to outcome: TrackerOutcome) async throws {
        _ = try await client.post("rest/api/3/issue/\(key)/transitions", body: ["transition": ["id": outcome.id]])
    }

    /// Gives the issue to someone, or to nobody.
    public func assign(_ key: String, to person: TeamMember?) async throws {
        _ = try await client.put("rest/api/3/issue/\(key)/assignee", body: ["accountId": person.map { $0.id as Any } ?? NSNull()])
    }

    public func priorities() async throws -> [String] {
        (try await client.get("rest/api/3/priority") as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    public func setPriority(_ key: String, to name: String) async throws {
        _ = try await client.put("rest/api/3/issue/\(key)", body: ["fields": ["priority": ["name": name]]])
    }

    public func comment(_ key: String, _ markdown: String) async throws {
        _ = try await client.post("rest/api/3/issue/\(key)/comment", body: ["body": JiraMarkdown.document(markdown)])
    }

    /// The issue as a task's item — its description with it — for taking it into the project's work.
    public func item(_ key: String) async throws -> SourceItem? {
        try await issues.current(key)
    }
}
