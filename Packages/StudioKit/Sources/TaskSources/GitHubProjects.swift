import Foundation
import Store

/// A GitHub project board (Projects) over GitHub's GraphQL API: an organisation's or a user's, by its number. Its
/// items are issues, pull requests and drafts; the board's Status column is their state.
struct GitHubProjectAPI: Sendable {
    let owner: String
    let number: Int
    let client: JSONClient

    init(owner: String, number: Int, token: String?, transport: @escaping HTTPTransport, api: URL = URL(string: "https://api.github.com/graphql")!) {
        self.owner = owner.trimmingCharacters(in: CharacterSet(charactersIn: "@/ "))
        self.number = number
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        client = JSONClient(base: api, headers: token.map { ["Authorization": "Bearer \($0)"] } ?? [:], transport: transport, name: "GitHub Projects") { status in
            status == 401 ? " GitHub's project boards need a token with the read:project scope (project to move items)." : ""
        }
    }

    /// One item of the board: what it holds and its column.
    struct Item: Sendable {
        let id: String
        /// `owner/repo#12` for an issue or pull request; `draft:<id>` for a draft.
        let reference: String
        let title: String
        let body: String
        let url: String
        /// OPEN, CLOSED or MERGED; nil for a draft.
        let state: String?
        let isPullRequest: Bool
        let status: String?
        let assignees: [String]
        let labels: [String]
    }

    /// The board's id, its Status field and that field's columns.
    struct Board: Sendable {
        let id: String
        let url: String
        let statusField: String?
        let columns: [(id: String, name: String)]
    }

    /// The pull request's `state` is aliased: an issue's (IssueState) and a pull request's (PullRequestState) are
    /// different types, and GitHub refuses a query that asks for both under one name.
    static let content = """
    content { __typename
      ... on Issue { number title body url state repository { nameWithOwner } assignees(first: 10) { nodes { login } } labels(first: 20) { nodes { name } } }
      ... on PullRequest { number title body url prState: state repository { nameWithOwner } assignees(first: 10) { nodes { login } } labels(first: 20) { nodes { name } } }
      ... on DraftIssue { title body }
    }
    """

    /// A query for the board, whether the owner is an organisation or a user.
    private func board(_ fields: String, variables: [String: Any] = [:]) async throws -> [String: Any] {
        var problem: Error?
        for kind in ["organization", "user"] {
            let names = variables.keys.sorted().map { "$\($0): \($0 == "after" ? "String" : "String!")" }
            let declared = (["$owner: String!", "$number: Int!"] + names).joined(separator: ", ")
            let text = "query(\(declared)) { \(kind)(login: $owner) { projectV2(number: $number) { \(fields) } } }"
            do {
                let data = try await query(text, variables.merging(["owner": owner, "number": number]) { $1 })
                if let project = (data[kind] as? [String: Any])?["projectV2"] as? [String: Any] { return project }
            } catch {
                problem = error
            }
        }
        throw problem ?? TaskSourceError("GitHub has no project #\(number) of \(owner), or the token can't see it.")
    }

    func query(_ text: String, _ variables: [String: Any]) async throws -> [String: Any] {
        let answer = try await client.post("", body: ["query": text, "variables": variables]) as? [String: Any] ?? [:]
        let data = answer["data"] as? [String: Any] ?? [:]
        if let errors = answer["errors"] as? [[String: Any]], let first = errors.first, data.values.allSatisfy({ $0 is NSNull }) {
            throw TaskSourceError("GitHub: \(first["message"] as? String ?? "the query failed").")
        }
        return data
    }

    func boardInfo() async throws -> Board {
        let project = try await board("id url field(name: \"Status\") { ... on ProjectV2SingleSelectField { id options { id name } } }")
        let field = project["field"] as? [String: Any]
        let options = (field?["options"] as? [[String: Any]] ?? []).compactMap { option -> (id: String, name: String)? in
            guard let id = option["id"] as? String, let name = option["name"] as? String else { return nil }
            return (id, name)
        }
        return Board(id: project["id"] as? String ?? "", url: project["url"] as? String ?? "", statusField: field?["id"] as? String, columns: options)
    }

    /// Every item that isn't archived, up to 500; `truncated` when the board has more than were read.
    func items() async throws -> (items: [Item], truncated: Bool) {
        var found: [Item] = []
        var after: String?
        for _ in 0..<5 {
            var variables: [String: Any] = [:]
            if let after { variables["after"] = after }
            let project = try await board("""
            items(first: 100\(after == nil ? "" : ", after: $after")) { pageInfo { hasNextPage endCursor }
              nodes { id isArchived fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } } \(Self.content) } }
            """, variables: variables)
            let items = project["items"] as? [String: Any] ?? [:]
            found += (items["nodes"] as? [[String: Any]] ?? []).compactMap(item)
            let page = items["pageInfo"] as? [String: Any]
            guard page?["hasNextPage"] as? Bool == true, let cursor = page?["endCursor"] as? String else { return (found, false) }
            after = cursor
        }
        return (found, true)
    }

    func item(_ node: [String: Any]) -> Item? {
        guard let id = node["id"] as? String, node["isArchived"] as? Bool != true, let content = node["content"] as? [String: Any],
              let title = content["title"] as? String else { return nil }
        let status = (node["fieldValueByName"] as? [String: Any])?["name"] as? String
        let kind = content["__typename"] as? String
        let names: (String) -> [String] = { key in
            ((content[key] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).compactMap { $0["login"] as? String ?? $0["name"] as? String }
        }
        let reference: String
        if let repository = (content["repository"] as? [String: Any])?["nameWithOwner"] as? String, let number = content["number"] as? Int {
            reference = "\(repository)#\(number)"
        } else {
            reference = "draft:\(id)"
        }
        return Item(id: id, reference: reference, title: title, body: content["body"] as? String ?? "", url: content["url"] as? String ?? "",
                    state: kind == "DraftIssue" ? nil : (content["state"] ?? content["prState"]) as? String, isPullRequest: kind == "PullRequest",
                    status: status, assignees: names("assignees"), labels: names("labels"))
    }

    /// Words a finished column is called by.
    static func isDone(_ column: String?) -> Bool {
        guard let name = column?.lowercased() else { return false }
        return ["done", "closed", "complete", "shipped", "released", "готов", "сделан", "выполнен", "закрыт"].contains { name.contains($0) }
    }

    static func phase(_ column: String?) -> TrackerPhase {
        guard let name = column?.lowercased() else { return .toDo }
        if isDone(name) { return .done }
        let started = ["progress", "doing", "review", "testing", "qa", "work", "работ", "ревью", "тест", "проверк"]
        return started.contains { name.contains($0) } ? .inProgress : .toDo
    }
}

/// A GitHub board's items that aren't finished — the issue or pull request still open and not in a done column —
/// with all of the labels and, when given, that assignee (`none` for nobody's).
struct GitHubProjectItems: ItemReader {
    let api: GitHubProjectAPI
    let labels: [String]
    let assignee: String?

    func open() async throws -> [SourceItem] {
        try await api.items().items.filter(matches).map(item).filter(\.isOpen)
    }

    /// When the board has more items than were read and this one isn't among them, nothing is known of it: it comes
    /// back still open, so the sync leaves its task as it is rather than taking it for closed.
    func current(_ reference: String) async throws -> SourceItem? {
        let (items, truncated) = try await api.items()
        if let found = items.first(where: { $0.reference == reference }) { return item(found) }
        guard truncated else { return nil }
        return SourceItem(reference: reference, title: "", details: "", url: "", isOpen: true)
    }

    private func matches(_ item: GitHubProjectAPI.Item) -> Bool {
        let lowered = Set(item.labels.map { $0.lowercased() })
        guard labels.allSatisfy({ lowered.contains($0.lowercased()) }) else { return false }
        switch assignee?.lowercased() {
        case nil, "": return true
        case "none": return item.assignees.isEmpty
        case let login?: return item.assignees.contains { $0.lowercased() == login }
        }
    }

    private func item(_ item: GitHubProjectAPI.Item) -> SourceItem {
        let body = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let what = item.isPullRequest ? "pull request" : item.state == nil ? "draft" : "issue"
        let place = item.url.isEmpty ? "#\(api.number) of \(api.owner)" : item.url
        let open = item.state != "CLOSED" && item.state != "MERGED" && !GitHubProjectAPI.isDone(item.status)
        return SourceItem(reference: item.reference, title: item.title,
                          details: (body.isEmpty ? "" : body + "\n\n") + "GitHub \(what) on project #\(api.number) (\(item.status ?? "no status")): \(place)",
                          url: item.url, isOpen: open, state: item.status, phase: open ? GitHubProjectAPI.phase(item.status) : .done,
                          assignee: item.assignees.first.map { TeamMember(id: $0, name: $0) })
    }
}

/// A comment on the issue or pull request through its repository, and the item moved to another column of the board.
struct GitHubProjectWriter: ItemWriter {
    let api: GitHubProjectAPI
    let token: String?
    let transport: HTTPTransport
    var trackerName: String { "GitHub" }
    var canAssign: Bool { true }

    /// The issue's repository and number: `owner/repo#12`; nil for a draft.
    private func issue(_ reference: String) -> (api: GitHubAPI, number: Int)? {
        guard !reference.hasPrefix("draft:"), let hash = reference.lastIndex(of: "#"), let number = Int(reference[reference.index(after: hash)...]) else { return nil }
        return (GitHubAPI(repository: String(reference[..<hash]), token: token, transport: transport), number)
    }

    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        guard let issue = issue(reference) else { return [] }
        return try await issue.api.assignees(matching: query)
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        guard let issue = issue(reference) else { throw TaskSourceError("A draft on a GitHub board is given to nobody: turn it into an issue first.") }
        try await issue.api.assign(issue.number, to: person)
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        try await api.boardInfo().columns.map { TrackerOutcome(id: "status:" + $0.id, name: $0.name, isDone: GitHubProjectAPI.isDone($0.name)) }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard !reference.hasPrefix("draft:"), let hash = reference.lastIndex(of: "#"), let number = Int(reference[reference.index(after: hash)...]) else {
                throw TaskSourceError("A draft on a GitHub board takes no comments: turn it into an issue first.")
            }
            let repository = GitHubAPI(repository: String(reference[..<hash]), token: token, transport: transport)
            _ = try await repository.client.post("repos/\(repository.repository)/issues/\(number)/comments", body: ["body": comment])
        }
        guard let outcome, outcome.id.hasPrefix("status:") else { return }
        let board = try await api.boardInfo()
        guard let field = board.statusField else { throw TaskSourceError("The board has no Status field to move the item in.") }
        let (items, truncated) = try await api.items()
        guard let item = items.first(where: { $0.reference == reference }) else {
            throw TaskSourceError(truncated ? "\(reference) isn’t among the board’s first 500 items, so it can’t be moved from AI Studio."
                                            : "\(reference) is no longer on the board.")
        }
        _ = try await api.query("""
        mutation($project: ID!, $item: ID!, $field: ID!, $option: String!) {
          updateProjectV2ItemFieldValue(input: { projectId: $project, itemId: $item, fieldId: $field, value: { singleSelectOptionId: $option } }) { projectV2Item { id } }
        }
        """, ["project": board.id, "item": item.id, "field": field, "option": String(outcome.id.dropFirst("status:".count))])
    }
}
