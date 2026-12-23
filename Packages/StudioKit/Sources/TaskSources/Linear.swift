import Foundation
import Store

/// A Linear team's open issues over its GraphQL API, with a personal API key: those with all of the labels
/// and, when given, that assignee (`me`, an email, or `none`).
struct LinearIssues: ItemReader {
    let team: String
    let labels: [String]
    let assignee: String?
    let client: JSONClient

    init(team: String, labels: [String], assignee: String?, apiKey: String?, transport: @escaping HTTPTransport,
         api: URL = URL(string: "https://api.linear.app/graphql")!) {
        self.team = team
        self.labels = labels
        self.assignee = assignee
        client = JSONClient(base: api, headers: ["Authorization": apiKey ?? ""], transport: transport, name: "Linear") { status in
            status == 400 || status == 401 ? " Check the Linear API key in Settings." : ""
        }
    }

    private static let fields = "identifier title description url updatedAt startedAt dueDate priorityLabel state { type name } assignee { id name email }"
    private static let closed: Set<String> = ["completed", "canceled"]

    func open() async throws -> [SourceItem] {
        var filter: [String: Any] = [
            "team": ["key": ["eq": team]],
            "state": ["type": ["nin": Array(Self.closed)]],
        ]
        if !labels.isEmpty { filter["and"] = labels.map { ["labels": ["some": ["name": ["eqIgnoreCase": $0]]]] } }
        switch assignee?.lowercased() {
        case nil, "": break
        case "me": filter["assignee"] = ["isMe": ["eq": true]]
        case "none": filter["assignee"] = ["null": true]
        default: filter["assignee"] = ["email": ["eq": assignee!]]
        }
        let data = try await query("query($filter: IssueFilter) { issues(filter: $filter, first: 100) { nodes { \(Self.fields) } } }", ["filter": filter])
        let nodes = ((data["issues"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        return nodes.compactMap(item)
    }

    func current(_ reference: String) async throws -> SourceItem? {
        do {
            let data = try await query("query($id: String!) { issue(id: $id) { \(Self.fields) } }", ["id": reference])
            return (data["issue"] as? [String: Any]).flatMap(item)
        } catch let error as TaskSourceError where error.message.localizedCaseInsensitiveContains("not found") {
            return nil
        }
    }

    func query(_ text: String, _ variables: [String: Any]) async throws -> [String: Any] {
        let answer = try await client.post("", body: ["query": text, "variables": variables]) as? [String: Any] ?? [:]
        if let errors = answer["errors"] as? [[String: Any]], let first = errors.first {
            throw TaskSourceError("Linear: \(first["message"] as? String ?? "the query failed").")
        }
        return answer["data"] as? [String: Any] ?? [:]
    }

    private func item(_ issue: [String: Any]) -> SourceItem? {
        guard let identifier = issue["identifier"] as? String, let title = issue["title"] as? String else { return nil }
        let url = issue["url"] as? String ?? ""
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let state = (issue["state"] as? [String: Any])?["type"] as? String ?? ""
        let phase: TrackerPhase? = switch state {
        case "backlog", "unstarted", "triage": .toDo
        case "started": .inProgress
        case "completed", "canceled": .done
        default: nil
        }
        return SourceItem(reference: identifier, title: title,
                          details: (description.isEmpty ? "" : description + "\n\n") + "Linear issue \(identifier): \(url)",
                          url: url, isOpen: !Self.closed.contains(state),
                          state: (issue["state"] as? [String: Any])?["name"] as? String, phase: phase, isCancelled: state == "canceled",
                          assignee: (issue["assignee"] as? [String: Any]).flatMap { person in
                              (person["id"] as? String).map { TeamMember(id: $0, name: person["name"] as? String ?? $0, email: person["email"] as? String) }
                          },
                          updated: TrackerComment.date(issue["updatedAt"]),
                          priority: (issue["priorityLabel"] as? String).flatMap { $0 == "No priority" ? nil : $0 },
                          due: TrackerComment.day(issue["dueDate"]), started: TrackerComment.date(issue["startedAt"]))
    }
}

/// Jira issues a JQL query finds, over the REST API v3 with an email and an API token; done ones are left out.
struct JiraIssues: ItemReader {
    let site: URL
    let jql: String
    let client: JSONClient
    let me = JiraMe()
    var knowsMine: Bool { true }

    init(site: String, email: String, token: String?, jql: String, transport: @escaping HTTPTransport) throws {
        self.site = try Self.siteURL(site)
        self.jql = jql
        let credentials = Data("\(email):\(token ?? "")".utf8).base64EncodedString()
        client = JSONClient(base: self.site, headers: ["Authorization": "Basic \(credentials)"], transport: transport, name: "Jira") { status in
            status == 401 || status == 403 ? " Check the email and the Jira API token in Settings." : ""
        }
    }

    static let fields = "summary,description,status,assignee,attachment"

    static func siteURL(_ site: String) throws -> URL {
        guard let url = URL(string: site.hasPrefix("http") ? site : "https://" + site), url.host() != nil else {
            throw TaskSourceError("“\(site)” isn’t a Jira site’s address, such as https://acme.atlassian.net.")
        }
        return url
    }

    /// The query with done issues left out; its own ORDER BY goes last.
    var openQuery: String { Self.openQuery(jql) }

    static func openQuery(_ jql: String) -> String {
        var query = jql.trimmingCharacters(in: .whitespacesAndNewlines)
        var order = ""
        if let range = query.range(of: "order by", options: [.caseInsensitive, .backwards]) {
            order = " " + query[range.lowerBound...]
            query = String(query[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return (query.isEmpty ? "" : "(\(query)) AND ") + "statusCategory != Done" + order
    }

    func open() async throws -> [SourceItem] {
        let found = try await client.get("rest/api/3/search/jql", query: [
            URLQueryItem(name: "jql", value: openQuery), URLQueryItem(name: "fields", value: Self.fields),
            URLQueryItem(name: "maxResults", value: "100"),
        ])
        var items: [SourceItem] = []
        for issue in (found as? [String: Any])?["issues"] as? [[String: Any]] ?? [] {
            if let item = await item(issue) { items.append(item) }
        }
        return items
    }

    func current(_ reference: String) async throws -> SourceItem? {
        do {
            guard let issue = try await client.get("rest/api/3/issue/\(reference)", query: [URLQueryItem(name: "fields", value: Self.fields)]) as? [String: Any]
            else { return nil }
            return await item(issue)
        } catch let error as TaskSourceError where error.status == 404 {
            return nil
        }
    }

    private func item(_ issue: [String: Any]) async -> SourceItem? {
        guard var item = plainItem(issue) else { return nil }
        item.isMine = await me.isMine((issue["fields"] as? [String: Any])?["assignee"], look: look)
        return item
    }

    /// Who the account is, asked once.
    func myself() async -> JiraPerson? { await me.person(look) }

    private var look: @Sendable () async throws -> JiraPerson {
        { [client] in
            guard let user = try await client.get("rest/api/3/myself", query: []) as? [String: Any], let person = JiraPerson(user) else {
                throw TaskSourceError("Jira didn’t say who the account is.")
            }
            return person
        }
    }

    private func plainItem(_ issue: [String: Any]) -> SourceItem? {
        guard let key = issue["key"] as? String, let fields = issue["fields"] as? [String: Any], let summary = fields["summary"] as? String else { return nil }
        let url = site.appending(path: "browse/\(key)").absoluteString
        let description = Self.plainText(fields["description"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let status = fields["status"] as? [String: Any]
        let category = (status?["statusCategory"] as? [String: Any])?["key"] as? String
        var item = SourceItem(reference: key, title: summary,
                          details: Self.details(description, key: key, url: url),
                          url: url, isOpen: category != "done", state: status?["name"] as? String,
                          phase: category.flatMap { ["new": .toDo, "indeterminate": .inProgress, "done": .done][$0] })
        item.attachmentNames = TrackerAttachment.names(fields["attachment"])
        return item
    }

    /// A task's details for an issue: its description, then the issue's key and page.
    public static func details(_ description: String, key: String, url: String) -> String {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text.isEmpty ? "" : text + "\n\n") + "Jira issue \(key): \(url)"
    }

    /// Markdown out of Atlassian's document format: blocks on lines of their own, lists, code and marks kept.
    static func plainText(_ node: Any?) -> String { JiraMarkdown.markdown(node) }
}
