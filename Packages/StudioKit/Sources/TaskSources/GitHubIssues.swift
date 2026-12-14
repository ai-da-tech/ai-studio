import Foundation
import Store

/// GitHub's REST API for one repository, with a token when there is one (public repositories work without,
/// at GitHub's lower rate).
struct GitHubAPI: Sendable {
    let repository: String
    let client: JSONClient

    init(repository: String, token: String?, transport: @escaping HTTPTransport, api: URL = URL(string: "https://api.github.com")!) {
        self.repository = repository
        var headers = ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"]
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        if let token { headers["Authorization"] = "Bearer \(token)" }
        client = JSONClient(base: api, headers: headers, transport: transport, name: "GitHub for \(repository)") { status in
            switch status {
            case 401: " The GitHub token in Settings isn’t valid."
            case 403, 429: token == nil ? " Add a GitHub token in Settings for a higher limit or a private repository." : ""
            case 404: token == nil ? " A private repository needs a GitHub token in Settings." : ""
            default: ""
            }
        }
    }

    func get(_ path: String, query: [URLQueryItem] = []) async throws -> Any {
        try await client.get(path, query: query)
    }

    /// GET under the repository; nil when it says 404 or 410, as for a deleted issue.
    func find(_ path: String) async throws -> [String: Any]? {
        do {
            return try await get("repos/\(repository)/\(path)") as? [String: Any]
        } catch let error as TaskSourceError where error.status == 404 || error.status == 410 {
            return nil
        }
    }
}

/// A GitHub repository's open issues, with all of the labels and, when given, that assignee.
public struct GitHubIssues: Sendable {
    let api: GitHubAPI
    let labels: [String]
    let assignee: String?

    public init(repository: String, token: String?, labels: [String] = [], assignee: String? = nil,
                transport: @escaping HTTPTransport = urlSessionTransport) {
        api = GitHubAPI(repository: repository, token: token, transport: transport)
        self.labels = labels
        self.assignee = assignee
    }

    public func open(pages: Int = 5) async throws -> [SourceItem] {
        var items: [SourceItem] = []
        for page in 1...pages {
            var query = [URLQueryItem(name: "state", value: "open"), URLQueryItem(name: "per_page", value: "100"),
                         URLQueryItem(name: "page", value: String(page))]
            if !labels.isEmpty { query.append(URLQueryItem(name: "labels", value: labels.joined(separator: ","))) }
            if let assignee, !assignee.isEmpty { query.append(URLQueryItem(name: "assignee", value: assignee)) }
            guard let list = try await api.get("repos/\(api.repository)/issues", query: query) as? [[String: Any]] else {
                throw TaskSourceError("GitHub sent something other than a list of issues.")
            }
            items += list.compactMap(item)
            if list.count < 100 { break }
        }
        return items
    }

    /// One issue as it is now; nil when it is gone or turned out to be a pull request.
    public func issue(_ number: Int) async throws -> SourceItem? {
        try await api.find("issues/\(number)").flatMap(item)
    }

    private func item(_ issue: [String: Any]) -> SourceItem? {
        // The issues API lists pull requests too.
        guard issue["pull_request"] == nil, let number = issue["number"] as? Int, let title = issue["title"] as? String else { return nil }
        let url = issue["html_url"] as? String ?? "https://github.com/\(api.repository)/issues/\(number)"
        let body = (issue["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return SourceItem(
            reference: "\(api.repository)#\(number)", title: title,
            details: (body.isEmpty ? "" : body + "\n\n") + "GitHub issue: \(url)",
            url: url, isOpen: (issue["state"] as? String) != "closed",
            isCancelled: issue["state_reason"] as? String == "not_planned",
            assignee: (issue["assignee"] as? [String: Any]).flatMap { person in
                (person["login"] as? String).map { TeamMember(id: $0, name: $0) }
            },
            updated: TrackerComment.date(issue["updated_at"]),
            // GitHub's issues have no due date of their own; their milestone's is the nearest thing.
            due: TrackerComment.date((issue["milestone"] as? [String: Any])?["due_on"])
        )
    }
}

extension GitHubIssues: ItemReader {
    func open() async throws -> [SourceItem] { try await open(pages: 5) }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let number = number(in: reference) else { return nil }
        return try await issue(number)
    }
}
