import Foundation
import Store

/// Redmine's REST API on one server, for one project by its identifier (every project when empty), with a user's API key (My account → API
/// access key; the server's REST API must be on).
struct RedmineAPI: Sendable {
    let server: URL
    let project: String
    let client: JSONClient

    init(server: String, project: String, key: String?, transport: @escaping HTTPTransport) throws {
        guard let url = URL(string: server.hasPrefix("http") ? server : "https://" + server), url.host() != nil else {
            throw TaskSourceError("“\(server)” isn’t a Redmine server’s address, such as https://redmine.acme.com.")
        }
        self.server = url
        let project = project.trimmingCharacters(in: .whitespaces)
        self.project = project
        let key = key.flatMap { $0.isEmpty ? nil : $0 }
        client = JSONClient(base: url, headers: key.map { ["X-Redmine-API-Key": $0] } ?? [:], transport: transport, name: "Redmine") { status in
            switch status {
            case 401, 403: " Check the Redmine API key, and that the server's REST API is on (Administration → Settings → API)."
            case 404: project.isEmpty ? " Redmine doesn't have it, or the key can't see it." : " Redmine has no project “\(project)”, or the key can't see it."
            default: ""
            }
        }
    }

    func url(of id: Int) -> String { server.appending(path: "issues/\(id)").absoluteString }

    /// The issue as Redmine gives it, with what `include` asks for.
    func issue(_ id: Int, include: String? = nil) async throws -> [String: Any] {
        let found = try await client.get("issues/\(id).json", query: include.map { [URLQueryItem(name: "include", value: $0)] } ?? []) as? [String: Any]
        guard let issue = found?["issue"] as? [String: Any] else { throw TaskSourceError("Redmine didn’t give issue #\(id).") }
        return issue
    }

    /// Each status's id and whether it closes the issue.
    func statuses() async throws -> [(id: Int, name: String, isClosed: Bool)] {
        let found = try await client.get("issue_statuses.json") as? [String: Any]
        return (found?["issue_statuses"] as? [[String: Any]] ?? []).compactMap { status in
            guard let id = status["id"] as? Int, let name = status["name"] as? String else { return nil }
            return (id, name, status["is_closed"] as? Bool ?? false)
        }
    }

    static func phase(_ name: String?, closed: Bool) -> TrackerPhase {
        if closed { return .done }
        guard let name = name?.lowercased() else { return .toDo }
        let started = ["progress", "resolved", "feedback", "review", "testing", "работ", "решен", "обратн", "тест", "проверк"]
        return started.contains { name.contains($0) } ? .inProgress : .toDo
    }
}

/// A Redmine project's open issues — with all of the labels as its tracker or category names, and, when given,
/// that assignee (`me`, a user's id, or `none`).
struct RedmineIssues: ItemReader {
    let api: RedmineAPI
    let labels: [String]
    let assignee: String?

    func open() async throws -> [SourceItem] {
        // Every project's issues when none is named.
        var query = (api.project.isEmpty ? [] : [URLQueryItem(name: "project_id", value: api.project)]) + [
            URLQueryItem(name: "status_id", value: "open"), URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "sort", value: "updated_on:desc"),
        ]
        switch assignee?.lowercased() {
        case nil, "": break
        case "none": query.append(URLQueryItem(name: "assigned_to_id", value: "!*"))
        case let who?: query.append(URLQueryItem(name: "assigned_to_id", value: who))
        }
        let found = try await api.client.get("issues.json", query: query) as? [String: Any]
        let issues = found?["issues"] as? [[String: Any]] ?? []
        let wanted = labels.map { $0.lowercased() }
        return issues.filter { issue in
            let names = [issue["tracker"], issue["category"]].compactMap { ($0 as? [String: Any])?["name"] as? String }.map { $0.lowercased() }
            return wanted.allSatisfy(names.contains)
        }.compactMap { item($0, closed: false) }
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let id = Self.id(reference) else { return nil }
        let found: [String: Any]?
        do {
            found = try await api.client.get("issues/\(id).json") as? [String: Any]
        } catch let error as TaskSourceError where error.status == 404 {
            return nil
        }
        guard let issue = found?["issue"] as? [String: Any] else { return nil }
        let status = issue["status"] as? [String: Any]
        // `is_closed` comes with the issue from Redmine 5.1; older servers list it with the statuses.
        var closed = status?["is_closed"] as? Bool
        if closed == nil, let statusID = status?["id"] as? Int {
            closed = try await api.statuses().first { $0.id == statusID }?.isClosed
        }
        return item(issue, closed: closed ?? false)
    }

    func comments(of reference: String) async throws -> [TrackerComment] {
        guard let id = Self.id(reference) else { return [] }
        let found = try await api.client.get("issues/\(id).json", query: [URLQueryItem(name: "include", value: "journals")]) as? [String: Any]
        let journals = (found?["issue"] as? [String: Any])?["journals"] as? [[String: Any]] ?? []
        return journals.compactMap { journal in
            guard let id = journal["id"] as? Int, let notes = journal["notes"] as? String,
                  !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let user = journal["user"] as? [String: Any]
            return TrackerComment(id: String(id), author: user?["name"] as? String ?? "", body: notes,
                                  created: TrackerComment.date(journal["created_on"]), authorID: (user?["id"] as? Int).map(String.init))
        }
    }

    /// The API key's user.
    func account() async -> TrackerAccount? {
        guard let user = (try? await api.client.get("users/current.json") as? [String: Any])?["user"] as? [String: Any] else { return nil }
        let name = [user["firstname"] as? String, user["lastname"] as? String].compactMap { $0 }.joined(separator: " ")
        return TrackerAccount(id: user["id"], name: name)
    }

    static func id(_ reference: String) -> Int? {
        Int(reference.split(separator: "#").last.map(String.init) ?? reference)
    }

    private func item(_ issue: [String: Any], closed: Bool) -> SourceItem? {
        guard let id = issue["id"] as? Int, let subject = issue["subject"] as? String else { return nil }
        let url = api.url(of: id)
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = (issue["status"] as? [String: Any])?["name"] as? String
        let reference = "\(api.project)#\(id)"
        return SourceItem(reference: reference, title: subject,
                          details: (description.isEmpty ? "" : description + "\n\n") + "Redmine issue #\(id): \(url)",
                          url: url, isOpen: !closed, state: status, phase: RedmineAPI.phase(status, closed: closed),
                          assignee: (issue["assigned_to"] as? [String: Any]).flatMap { person in
                              (person["id"] as? Int).map { TeamMember(id: String($0), name: person["name"] as? String ?? String($0)) }
                          },
                          updated: TrackerComment.date(issue["updated_on"]),
                          priority: (issue["priority"] as? [String: Any])?["name"] as? String,
                          due: TrackerComment.day(issue["due_date"]))
    }
}

/// A note on the issue, and the issue moved to another status.
struct RedmineWriter: ItemWriter {
    let api: RedmineAPI
    var trackerName: String { "Redmine" }
    var canAssign: Bool { true }
    var hasPriorities: Bool { true }

    /// The project's members, those who can be given its issues; people go by their user id. A source of every
    /// project takes the issue's own project.
    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        var project = api.project
        if project.isEmpty {
            guard let id = RedmineIssues.id(reference) else { return [] }
            guard let projectID = (try await api.issue(id)["project"] as? [String: Any])?["id"] as? Int else {
                throw TaskSourceError("Redmine didn’t say which project issue #\(id) is in.")
            }
            project = String(projectID)
        }
        let found = try await api.client.get("projects/\(project)/memberships.json", query: [URLQueryItem(name: "limit", value: "100")]) as? [String: Any]
        let all = (found?["memberships"] as? [[String: Any]] ?? []).compactMap { membership -> TrackerPerson? in
            guard let user = membership["user"] as? [String: Any], let id = user["id"] as? Int else { return nil }
            return TrackerPerson(id: String(id), name: user["name"] as? String ?? String(id))
        }
        return people(all, matching: query)
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        guard let id = RedmineIssues.id(reference) else { throw TaskSourceError("“\(reference)” isn’t a Redmine issue.") }
        _ = try await api.client.put("issues/\(id).json", body: ["issue": ["assigned_to_id": person.map { $0.id as Any } ?? ""]])
    }

    private func priorityList() async throws -> [(id: Int, name: String)] {
        let found = try await api.client.get("enumerations/issue_priorities.json") as? [String: Any]
        return (found?["issue_priorities"] as? [[String: Any]] ?? []).compactMap { priority in
            guard let id = priority["id"] as? Int, let name = priority["name"] as? String, priority["active"] as? Bool != false else { return nil }
            return (id, name)
        }
    }

    func priorities(of reference: String) async throws -> [String] { try await priorityList().map(\.name) }

    func setPriority(_ reference: String, to name: String) async throws {
        guard let id = RedmineIssues.id(reference) else { throw TaskSourceError("“\(reference)” isn’t a Redmine issue.") }
        guard let priority = try await priorityList().first(where: { $0.name == name }) else { throw TaskSourceError("Redmine has no priority \(name).") }
        _ = try await api.client.put("issues/\(id).json", body: ["issue": ["priority_id": priority.id]])
    }

    /// The statuses the workflow lets this issue move to (`allowed_statuses`, Redmine 5+); every status on older
    /// servers, which don't say.
    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        if let id = RedmineIssues.id(reference), let allowed = try await api.issue(id, include: "allowed_statuses")["allowed_statuses"] as? [[String: Any]] {
            return allowed.compactMap { status in
                guard let id = status["id"] as? Int, let name = status["name"] as? String else { return nil }
                return TrackerOutcome(id: String(id), name: name, isDone: status["is_closed"] as? Bool ?? false)
            }
        }
        return try await api.statuses().map { TrackerOutcome(id: String($0.id), name: $0.name, isDone: $0.isClosed) }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        guard let id = RedmineIssues.id(reference) else { throw TaskSourceError("“\(reference)” isn’t a Redmine issue.") }
        var changes: [String: Any] = [:]
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { changes["notes"] = comment }
        let status = outcome.flatMap { Int($0.id) }
        if let status { changes["status_id"] = status }
        guard !changes.isEmpty else { return }
        _ = try await api.client.put("issues/\(id).json", body: ["issue": changes])
        // Redmine answers 204 even when its workflow ignored the status: the issue is read again to be sure.
        guard let status, let outcome else { return }
        let now = (try await api.issue(id)["status"] as? [String: Any])
        if now?["id"] as? Int != status {
            let name = now?["name"] as? String
            throw TaskSourceError("Redmine didn’t move issue #\(id) to “\(outcome.name)”: its workflow doesn’t allow it for this user\(name.map { "; it is still “\($0)”" } ?? "").")
        }
    }
}
