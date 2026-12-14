import Foundation
import Store

/// GitLab's REST API v4 for one project on one server, with the server's token when there is one (public
/// projects on gitlab.com read without).
struct GitLabAPI: Sendable {
    let server: URL
    let project: String
    let client: JSONClient

    init(server: String, project: String, token: String?, transport: @escaping HTTPTransport) throws {
        guard let url = URL(string: server.hasPrefix("http") ? server : "https://" + server), url.host() != nil else {
            throw TaskSourceError("“\(server)” isn’t a GitLab server’s address, such as https://gitlab.com.")
        }
        self.server = url
        self.project = project.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        client = JSONClient(base: url.appending(path: "api/v4"), headers: token.map { ["PRIVATE-TOKEN": $0] } ?? [:], transport: transport, name: "GitLab") { status in
            switch status {
            case 401: " The GitLab token isn’t valid."
            case 403, 404: token == nil ? " A private project needs a GitLab token with the read_api scope." : " GitLab can’t see the project with this token."
            default: ""
            }
        }
    }

    /// `projects/group%2Fapp/…`.
    func path(_ rest: String) -> String {
        "projects/\(GitLabMergeRequestOpener.encoded(project))/\(rest)"
    }

    /// GET; nil when GitLab says 404, as for a deleted item.
    func find(_ rest: String) async throws -> [String: Any]? {
        do {
            return try await client.get(path(rest)) as? [String: Any]
        } catch let error as TaskSourceError where error.status == 404 {
            return nil
        }
    }

    /// The project's issue boards' columns, left to right, each a label: an issue is in the column whose label it
    /// has. Empty when the project has no board with label lists.
    func boardColumns() async -> [String] {
        let boards = (try? await client.get(path("boards")) as? [[String: Any]]) ?? []
        var columns: [String] = []
        for board in boards {
            let lists = (board["lists"] as? [[String: Any]] ?? []).sorted { ($0["position"] as? Int ?? 0) < ($1["position"] as? Int ?? 0) }
            for list in lists {
                if let name = (list["label"] as? [String: Any])?["name"] as? String, !columns.contains(name) { columns.append(name) }
            }
        }
        return columns
    }

    /// The board column an issue is in: the first of its labels that is one.
    static func column(of issue: [String: Any], among columns: [String]) -> String? {
        let labels = issue["labels"] as? [String] ?? []
        return columns.first { labels.contains($0) }
    }

    static func iid(in reference: String) -> Int? {
        reference.split(whereSeparator: { $0 == "#" || $0 == "!" }).last.flatMap { Int($0) }
    }
}

/// A GitLab project's open issues, with all of the labels and, when given, that assignee (`none` for unassigned).
struct GitLabIssues: ItemReader {
    let api: GitLabAPI
    let labels: [String]
    let assignee: String?

    func open() async throws -> [SourceItem] {
        var query = [URLQueryItem(name: "state", value: "opened"), URLQueryItem(name: "per_page", value: "100")]
        if !labels.isEmpty { query.append(URLQueryItem(name: "labels", value: labels.joined(separator: ","))) }
        switch assignee?.lowercased() {
        case nil, "": break
        case "none": query.append(URLQueryItem(name: "assignee_id", value: "None"))
        default: query.append(URLQueryItem(name: "assignee_username", value: assignee!))
        }
        let found = try await api.client.get(api.path("issues"), query: query) as? [[String: Any]] ?? []
        let columns = await api.boardColumns()
        return found.compactMap { item($0, columns: columns) }
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let iid = GitLabAPI.iid(in: reference) else { return nil }
        let columns = await api.boardColumns()
        return try await api.find("issues/\(iid)").flatMap { item($0, columns: columns) }
    }

    /// An issue; its state is its board column where the project has boards, else opened or closed.
    func item(_ issue: [String: Any], columns: [String]) -> SourceItem? {
        guard let iid = issue["iid"] as? Int, let title = issue["title"] as? String else { return nil }
        let url = issue["web_url"] as? String ?? ""
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reference = "\(api.project)#\(iid)"
        return SourceItem(reference: reference, title: title,
                          details: (description.isEmpty ? "" : description + "\n\n") + "GitLab issue \(reference): \(url)",
                          url: url, isOpen: issue["state"] as? String == "opened",
                          state: GitLabAPI.column(of: issue, among: columns),
                          phase: issue["state"] as? String == "closed" ? .done
                              // The board's first column is still to do; the ones after it are the work going on.
                              : GitLabAPI.column(of: issue, among: columns).map { $0 == columns.first ? .toDo : .inProgress } ?? .toDo,
                          assignee: (issue["assignee"] as? [String: Any]).flatMap { person in
                              (person["username"] as? String).map { TeamMember(id: $0, name: person["name"] as? String ?? $0) }
                          },
                          updated: TrackerComment.date(issue["updated_at"]),
                          due: TrackerComment.day(issue["due_date"]))
    }
}

/// A GitLab project's open merge requests that aren't drafts, with the labels and, when given, that reviewer.
struct GitLabMergeRequests: ItemReader {
    let api: GitLabAPI
    let labels: [String]
    let reviewer: String?

    func open() async throws -> [SourceItem] {
        var query = [URLQueryItem(name: "state", value: "opened"), URLQueryItem(name: "wip", value: "no"), URLQueryItem(name: "per_page", value: "100")]
        if !labels.isEmpty { query.append(URLQueryItem(name: "labels", value: labels.joined(separator: ","))) }
        switch reviewer?.lowercased() {
        case nil, "": break
        case "none": query.append(URLQueryItem(name: "reviewer_id", value: "None"))
        default: query.append(URLQueryItem(name: "reviewer_username", value: reviewer!))
        }
        let found = try await api.client.get(api.path("merge_requests"), query: query) as? [[String: Any]] ?? []
        return found.compactMap(item)
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let iid = GitLabAPI.iid(in: reference) else { return nil }
        return try await api.find("merge_requests/\(iid)").flatMap(item)
    }

    private func item(_ request: [String: Any]) -> SourceItem? {
        guard let iid = request["iid"] as? Int, let title = request["title"] as? String else { return nil }
        let url = request["web_url"] as? String ?? ""
        let description = (request["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let source = request["source_branch"] as? String ?? ""
        let target = request["target_branch"] as? String ?? ""
        let reference = "\(api.project)!\(iid)"
        let draft = (request["draft"] as? Bool ?? false) || (request["work_in_progress"] as? Bool ?? false)
        return SourceItem(reference: reference, title: "Review: \(title)",
                          details: "Review the merge request \(reference) (\(source) → \(target)): \(url)" + (description.isEmpty ? "" : "\n\n" + description),
                          url: url, isOpen: request["state"] as? String == "opened" && !draft,
                          isCancelled: request["state"] as? String == "closed")
    }
}

/// A note on the issue or merge request; an issue can be closed or reopened.
struct GitLabWriter: ItemWriter {
    let api: GitLabAPI
    /// Issues close; merge requests are only commented on, their merge is the user's.
    let isIssues: Bool
    var trackerName: String { "GitLab" }

    var canAssign: Bool { isIssues }

    /// The project's members — its groups' too — by part of a name or username; people go by their username.
    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        let found = try await api.client.get(api.path("members/all"), query: [
            URLQueryItem(name: "query", value: query), URLQueryItem(name: "per_page", value: "50"),
        ]) as? [[String: Any]] ?? []
        return found.filter { $0["state"] as? String != "blocked" }.compactMap { person in
            (person["username"] as? String).map { TrackerPerson(id: $0, name: person["name"] as? String ?? $0) }
        }
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        guard isIssues else { throw TaskSourceError("GitLab merge requests aren’t given to anyone from AI Studio.") }
        guard let iid = GitLabAPI.iid(in: reference) else { throw TaskSourceError("“\(reference)” isn’t an item of \(api.project).") }
        var ids: [Int] = []
        if let person {
            let users = try await api.client.get("users", query: [URLQueryItem(name: "username", value: person.id)]) as? [[String: Any]] ?? []
            guard let id = users.first?["id"] as? Int else { throw TaskSourceError("GitLab has no user \(person.id).") }
            ids = [id]
        }
        _ = try await api.client.put(api.path("issues/\(iid)"), body: ["assignee_ids": ids])
    }

    /// The board's other columns, then closing or reopening.
    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        guard isIssues, let iid = GitLabAPI.iid(in: reference) else { return [] }
        let issue = try await api.find("issues/\(iid)")
        let columns = await api.boardColumns()
        let here = issue.flatMap { GitLabAPI.column(of: $0, among: columns) }
        let moves = columns.filter { $0 != here }.map { TrackerOutcome(id: "column:" + $0, name: $0, isDone: false) }
        if issue?["state"] as? String == "closed" {
            return moves + [TrackerOutcome(id: "reopen", name: String(localized: "Reopen"), isDone: false)]
        }
        return moves + [TrackerOutcome(id: "close", name: String(localized: "Close as completed"), isDone: true)]
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        guard let iid = GitLabAPI.iid(in: reference) else { throw TaskSourceError("“\(reference)” isn’t an item of \(api.project).") }
        let kind = isIssues ? "issues" : "merge_requests"
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await api.client.post(api.path("\(kind)/\(iid)/notes"), body: ["body": comment])
        }
        switch outcome?.id {
        case "close": _ = try await api.client.put(api.path("issues/\(iid)"), body: ["state_event": "close"])
        case "reopen": _ = try await api.client.put(api.path("issues/\(iid)"), body: ["state_event": "reopen"])
        case let id? where id.hasPrefix("column:"):
            // Into a column: its label on, the other columns' off — as dragging the card on the board does.
            let column = String(id.dropFirst("column:".count))
            let others = await api.boardColumns().filter { $0 != column }
            _ = try await api.client.put(api.path("issues/\(iid)"), body: ["add_labels": column, "remove_labels": others.joined(separator: ",")])
        default: break
        }
    }
}
