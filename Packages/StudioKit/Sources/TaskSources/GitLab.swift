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
        return found.compactMap(item)
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let iid = GitLabAPI.iid(in: reference) else { return nil }
        return try await api.find("issues/\(iid)").flatMap(item)
    }

    private func item(_ issue: [String: Any]) -> SourceItem? {
        guard let iid = issue["iid"] as? Int, let title = issue["title"] as? String else { return nil }
        let url = issue["web_url"] as? String ?? ""
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reference = "\(api.project)#\(iid)"
        return SourceItem(reference: reference, title: title,
                          details: (description.isEmpty ? "" : description + "\n\n") + "GitLab issue \(reference): \(url)",
                          url: url, isOpen: issue["state"] as? String == "opened",
                          assignee: (issue["assignee"] as? [String: Any]).flatMap { person in
                              (person["username"] as? String).map { TeamMember(id: $0, name: person["name"] as? String ?? $0) }
                          },
                          updated: TrackerComment.date(issue["updated_at"]))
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

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        guard isIssues, let iid = GitLabAPI.iid(in: reference) else { return [] }
        if try await api.find("issues/\(iid)")?["state"] as? String == "closed" {
            return [TrackerOutcome(id: "reopen", name: String(localized: "Reopen"), isDone: false)]
        }
        return [TrackerOutcome(id: "close", name: String(localized: "Close as completed"), isDone: true)]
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
        default: break
        }
    }
}
