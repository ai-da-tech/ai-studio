import Foundation
import Store

/// YouTrack's REST API on one server — YouTrack Cloud (`https://acme.youtrack.cloud`) or a company's own — with a
/// permanent token.
struct YouTrackAPI: Sendable {
    let server: URL
    let client: JSONClient

    init(server: String, token: String?, transport: @escaping HTTPTransport) throws {
        guard let url = URL(string: server.hasPrefix("http") ? server : "https://" + server), url.host() != nil else {
            throw TaskSourceError("“\(server)” isn’t a YouTrack server’s address, such as https://acme.youtrack.cloud.")
        }
        self.server = url
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        client = JSONClient(base: url.appending(path: "api"), headers: token.map { ["Authorization": "Bearer \($0)"] } ?? [:],
                            transport: transport, name: "YouTrack") { status in
            status == 401 || status == 403 ? " Check the YouTrack token in Edit Project → Task Sources." : ""
        }
    }

    static let issueFields = "idReadable,summary,description,resolved,updated,customFields(name,value(name,login,fullName,isResolved))"

    /// The issue's Due Date field: milliseconds since 1970, as YouTrack keeps dates.
    static func due(of issue: [String: Any]) -> Date? {
        for field in issue["customFields"] as? [[String: Any]] ?? [] {
            guard let name = (field["name"] as? String)?.lowercased(), ["due date", "срок", "дата исполнения"].contains(name) else { continue }
            return (field["value"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        }
        return nil
    }

    /// The issue's Assignee and Priority fields.
    static func field(_ names: Set<String>, of issue: [String: Any]) -> [String: Any]? {
        for field in issue["customFields"] as? [[String: Any]] ?? [] {
            if let name = (field["name"] as? String)?.lowercased(), names.contains(name) { return field["value"] as? [String: Any] }
        }
        return nil
    }

    /// The issue's page.
    func url(of id: String) -> String { server.appending(path: "issue/\(id)").absoluteString }

    /// The state field's value, by the field called State or the first one holding a state.
    static func state(of issue: [String: Any]) -> (name: String?, resolved: Bool?) {
        for field in issue["customFields"] as? [[String: Any]] ?? [] {
            guard let name = field["name"] as? String, name.lowercased() == "state" || name.lowercased() == "состояние" else { continue }
            let value = field["value"] as? [String: Any]
            return (value?["name"] as? String, value?["isResolved"] as? Bool)
        }
        return (nil, nil)
    }

    static func phase(state: String?, resolved: Bool) -> TrackerPhase {
        if resolved { return .done }
        guard let name = state?.lowercased() else { return .toDo }
        let started = ["progress", "review", "testing", "verif", "work", "работ", "ревью", "тест", "проверк"]
        return started.contains { name.contains($0) } ? .inProgress : .toDo
    }
}

/// YouTrack issues a search query finds, unresolved ones only: `project: OPS #Unresolved`, `for: me`.
struct YouTrackIssues: ItemReader {
    let api: YouTrackAPI
    let query: String

    /// The query with resolved issues left out.
    var openQuery: String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.localizedCaseInsensitiveContains("#unresolved") ? text : (text.isEmpty ? "" : text + " ") + "#Unresolved"
    }

    func open() async throws -> [SourceItem] {
        let found = try await api.client.get("issues", query: [
            URLQueryItem(name: "query", value: openQuery), URLQueryItem(name: "fields", value: YouTrackAPI.issueFields),
            URLQueryItem(name: "$top", value: "200"),
        ])
        return (found as? [[String: Any]] ?? []).compactMap(item)
    }

    func current(_ reference: String) async throws -> SourceItem? {
        do {
            return (try await api.client.get("issues/\(reference)", query: [URLQueryItem(name: "fields", value: YouTrackAPI.issueFields)]) as? [String: Any])
                .flatMap(item)
        } catch let error as TaskSourceError where error.status == 404 {
            return nil
        }
    }

    func comments(of reference: String) async throws -> [TrackerComment] {
        let found = try await api.client.get("issues/\(reference)/comments", query: [
            URLQueryItem(name: "fields", value: "id,text,created,author(id,login,fullName)"), URLQueryItem(name: "$top", value: "100"),
        ])
        return (found as? [[String: Any]] ?? []).compactMap { comment in
            guard let id = comment["id"] as? String, let text = comment["text"] as? String else { return nil }
            let author = comment["author"] as? [String: Any]
            let created = (comment["created"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            return TrackerComment(id: id, author: author?["fullName"] as? String ?? author?["login"] as? String ?? "", body: text, created: created,
                                  authorID: author?["id"] as? String)
        }
    }

    /// The token's user.
    func account() async -> TrackerAccount? {
        guard let user = try? await api.client.get("users/me", query: [URLQueryItem(name: "fields", value: "id,login,fullName")]) as? [String: Any]
        else { return nil }
        return TrackerAccount(id: user["id"], name: user["fullName"] ?? user["login"])
    }

    private func item(_ issue: [String: Any]) -> SourceItem? {
        guard let id = issue["idReadable"] as? String, let summary = issue["summary"] as? String else { return nil }
        let url = api.url(of: id)
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let state = YouTrackAPI.state(of: issue)
        let resolved = issue["resolved"] is NSNumber || state.resolved == true
        return SourceItem(reference: id, title: summary, details: (description.isEmpty ? "" : description + "\n\n") + "YouTrack issue \(id): \(url)",
                          url: url, isOpen: !resolved, state: state.name, phase: YouTrackAPI.phase(state: state.name, resolved: resolved),
                          assignee: YouTrackAPI.field(["assignee", "исполнитель"], of: issue).flatMap { person in
                              (person["login"] as? String).map { TeamMember(id: $0, name: person["fullName"] as? String ?? $0) }
                          },
                          updated: (issue["updated"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) },
                          priority: YouTrackAPI.field(["priority", "приоритет"], of: issue)?["name"] as? String,
                          due: YouTrackAPI.due(of: issue))
    }
}

/// A comment, and the issue moved to another value of its State field — through YouTrack's commands, as typed in
/// its own command window.
struct YouTrackWriter: ItemWriter {
    let api: YouTrackAPI
    var trackerName: String { "YouTrack" }
    var canAssign: Bool { true }
    var hasPriorities: Bool { true }

    /// Those the issue may be given to: the users YouTrack finds by part of a name, login or email.
    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        let found = try await api.client.get("users", query: [
            URLQueryItem(name: "query", value: query.trimmingCharacters(in: .whitespaces)),
            URLQueryItem(name: "fields", value: "login,fullName,email,banned,guest"), URLQueryItem(name: "$top", value: "50"),
        ]) as? [[String: Any]] ?? []
        return found.filter { $0["banned"] as? Bool != true && $0["guest"] as? Bool != true }.compactMap { user in
            (user["login"] as? String).map { TrackerPerson(id: $0, name: user["fullName"] as? String ?? $0, email: user["email"] as? String) }
        }
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        _ = try await api.client.post("commands", body: ["query": "Assignee \(Self.word(person?.id ?? "Unassigned"))", "issues": [["idReadable": reference]]])
    }

    /// The values of the issue's Priority field, in its project's order.
    func priorities(of reference: String) async throws -> [String] {
        try await values(of: ["priority", "приоритет"], in: reference).map(\.name)
    }

    func setPriority(_ reference: String, to name: String) async throws {
        _ = try await api.client.post("commands", body: ["query": "Priority \(Self.word(name))", "issues": [["idReadable": reference]]])
    }

    /// A field's values as its project offers them, archived ones left out.
    private func values(of names: Set<String>, in reference: String) async throws -> [(field: String, name: String, resolved: Bool)] {
        let fields = try await api.client.get("issues/\(reference)/customFields", query: [
            URLQueryItem(name: "fields", value: "name,projectCustomField(bundle(values(name,isResolved,archived)))"),
        ])
        for field in fields as? [[String: Any]] ?? [] {
            guard let name = field["name"] as? String, names.contains(name.lowercased()) else { continue }
            let values = ((field["projectCustomField"] as? [String: Any])?["bundle"] as? [String: Any])?["values"] as? [[String: Any]] ?? []
            return values.compactMap { value in
                guard let text = value["name"] as? String, value["archived"] as? Bool != true else { return nil }
                return (name, text, value["isResolved"] as? Bool ?? false)
            }
        }
        return []
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        try await values(of: ["state", "состояние"], in: reference).map { TrackerOutcome(id: "\($0.field)\u{1}\($0.name)", name: $0.name, isDone: $0.resolved) }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await api.client.post("issues/\(reference)/comments", body: ["text": comment])
        }
        guard let outcome else { return }
        let parts = outcome.id.components(separatedBy: "\u{1}")
        let field = parts.count == 2 ? parts[0] : "State"
        _ = try await api.client.post("commands", body: [
            "query": "\(Self.word(field)) \(Self.word(outcome.name))",
            "issues": [["idReadable": reference]],
        ])
    }

    /// A word of a command, in braces when it has spaces: `State {In Progress}`.
    static func word(_ text: String) -> String { text.contains(" ") ? "{\(text)}" : text }
}
