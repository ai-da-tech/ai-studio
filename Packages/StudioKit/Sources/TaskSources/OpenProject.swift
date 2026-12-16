import Foundation
import Store

/// OpenProject's API v3 on one server, for one project by its identifier (every project when empty), with an API key (My account → Access
/// tokens), sent as OpenProject asks: the user `apikey` with the key as its password.
struct OpenProjectAPI: Sendable {
    let server: URL
    let project: String
    let client: JSONClient

    init(server: String, project: String, key: String?, transport: @escaping HTTPTransport) throws {
        guard let url = URL(string: server.hasPrefix("http") ? server : "https://" + server), url.host() != nil else {
            throw TaskSourceError("“\(server)” isn’t an OpenProject server’s address, such as https://acme.openproject.com.")
        }
        self.server = url
        let project = project.trimmingCharacters(in: .whitespaces)
        self.project = project
        let key = key.flatMap { $0.isEmpty ? nil : $0 }
        let headers = key.map { ["Authorization": "Basic " + Data("apikey:\($0)".utf8).base64EncodedString()] } ?? [:]
        client = JSONClient(base: url.appending(path: "api/v3"), headers: headers, transport: transport, name: "OpenProject") { status in
            switch status {
            case 401: " Check the OpenProject API key in Edit Project → Task Sources."
            case 404: project.isEmpty ? " OpenProject doesn't have it, or the key can't see it." : " OpenProject has no project “\(project)”, or the key can't see it."
            default: ""
            }
        }
    }

    /// The work packages of the project, or of every project when none is named: `projects//work_packages` is a 404.
    var workPackagesPath: String { project.isEmpty ? "work_packages" : "projects/\(project)/work_packages" }

    func url(of id: Int) -> String { server.appending(path: "work_packages/\(id)").absoluteString }

    /// Each status's id and whether it closes the work package.
    func statuses() async throws -> [(id: Int, name: String, isClosed: Bool)] {
        let found = try await client.get("statuses") as? [String: Any]
        let elements = (found?["_embedded"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []
        return elements.compactMap { status in
            guard let id = status["id"] as? Int, let name = status["name"] as? String else { return nil }
            return (id, name, status["isClosed"] as? Bool ?? false)
        }
    }

    static func phase(_ name: String?, closed: Bool) -> TrackerPhase {
        if closed { return .done }
        guard let name = name?.lowercased() else { return .toDo }
        let started = ["progress", "developed", "test", "review", "specified", "работ", "разработ", "тест", "проверк"]
        return started.contains { name.contains($0) } ? .inProgress : .toDo
    }

    /// The number at the end of a `/api/v3/…/12` link.
    static func id(inLink link: Any?) -> Int? {
        ((link as? [String: Any])?["href"] as? String)?.split(separator: "/").last.flatMap { Int($0) }
    }
}

/// An OpenProject project's open work packages — with all of the labels as their type names, and, when given,
/// that assignee (`me`, a user's id, or `none`).
struct OpenProjectWorkPackages: ItemReader {
    let api: OpenProjectAPI
    let labels: [String]
    let assignee: String?

    func open() async throws -> [SourceItem] {
        var filters: [[String: Any]] = [["status": ["operator": "o", "values": []]]]
        switch assignee?.lowercased() {
        case nil, "": break
        case "none": filters.append(["assignee": ["operator": "!*", "values": []]])
        case let who?: filters.append(["assignee": ["operator": "=", "values": [who]]])
        }
        let filterText = String(decoding: try JSONSerialization.data(withJSONObject: filters), as: UTF8.self)
        let found = try await api.client.get(api.workPackagesPath, query: [
            URLQueryItem(name: "filters", value: filterText), URLQueryItem(name: "pageSize", value: "200"),
            URLQueryItem(name: "sortBy", value: #"[["updatedAt","desc"]]"#),
        ]) as? [String: Any]
        let elements = (found?["_embedded"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []
        let wanted = labels.map { $0.lowercased() }
        return elements.filter { element in
            let type = (((element["_links"] as? [String: Any])?["type"] as? [String: Any])?["title"] as? String)?.lowercased()
            return wanted.allSatisfy { $0 == type }
        }.compactMap { item($0, closed: false) }
    }

    func current(_ reference: String) async throws -> SourceItem? {
        guard let id = Self.id(reference) else { return nil }
        let found: [String: Any]?
        do {
            found = try await api.client.get("work_packages/\(id)") as? [String: Any]
        } catch let error as TaskSourceError where error.status == 404 {
            return nil
        }
        guard let element = found else { return nil }
        let statusID = OpenProjectAPI.id(inLink: (element["_links"] as? [String: Any])?["status"])
        let closed = try await api.statuses().first { $0.id == statusID }?.isClosed ?? false
        return item(element, closed: closed)
    }

    func comments(of reference: String) async throws -> [TrackerComment] {
        guard let id = Self.id(reference) else { return [] }
        let found = try await api.client.get("work_packages/\(id)/activities") as? [String: Any]
        let elements = (found?["_embedded"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []
        return elements.compactMap { activity in
            guard let id = activity["id"] as? Int, let raw = (activity["comment"] as? [String: Any])?["raw"] as? String,
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let user = (activity["_links"] as? [String: Any])?["user"] as? [String: Any]
            return TrackerComment(id: String(id), author: user?["title"] as? String ?? "", body: raw, created: TrackerComment.date(activity["createdAt"]),
                                  authorID: (user?["href"] as? String).flatMap { $0.split(separator: "/").last.map(String.init) })
        }
    }

    /// The API key's user.
    func account() async -> TrackerAccount? {
        guard let user = try? await api.client.get("users/me") as? [String: Any] else { return nil }
        return TrackerAccount(id: user["id"], name: user["name"])
    }

    static func id(_ reference: String) -> Int? {
        Int(reference.split(separator: "#").last.map(String.init) ?? reference)
    }

    private func item(_ element: [String: Any], closed: Bool) -> SourceItem? {
        guard let id = element["id"] as? Int, let subject = element["subject"] as? String else { return nil }
        let url = api.url(of: id)
        let description = ((element["description"] as? [String: Any])?["raw"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = ((element["_links"] as? [String: Any])?["status"] as? [String: Any])?["title"] as? String
        let reference = "\(api.project)#\(id)"
        return SourceItem(reference: reference, title: subject,
                          details: (description.isEmpty ? "" : description + "\n\n") + "OpenProject work package #\(id): \(url)",
                          url: url, isOpen: !closed, state: status, phase: OpenProjectAPI.phase(status, closed: closed),
                          assignee: ((element["_links"] as? [String: Any])?["assignee"] as? [String: Any]).flatMap { link in
                              (link["href"] as? String).flatMap { $0.split(separator: "/").last.map(String.init) }.map { TeamMember(id: $0, name: link["title"] as? String ?? $0) }
                          },
                          updated: TrackerComment.date(element["updatedAt"]),
                          priority: ((element["_links"] as? [String: Any])?["priority"] as? [String: Any])?["title"] as? String,
                          due: TrackerComment.day(element["dueDate"]))
    }
}

/// A comment on the work package, and the package moved to another status.
struct OpenProjectWriter: ItemWriter {
    let api: OpenProjectAPI
    var trackerName: String { "OpenProject" }
    var canAssign: Bool { true }
    var hasPriorities: Bool { true }

    /// Those OpenProject lets the work package be given to; people go by their user id.
    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        guard let id = OpenProjectWorkPackages.id(reference) else { return [] }
        let found = try await api.client.get("work_packages/\(id)/available_assignees") as? [String: Any]
        let all = ((found?["_embedded"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []).compactMap { user -> TrackerPerson? in
            guard let number = user["id"] as? Int else { return nil }
            return TrackerPerson(id: String(number), name: user["name"] as? String ?? String(number), email: user["email"] as? String)
        }
        return people(all, matching: query)
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        try await change(reference, ["assignee": person.map { ["href": "/api/v3/users/\($0.id)"] as Any } ?? ["href": NSNull()]])
    }

    private func priorityList() async throws -> [(id: Int, name: String)] {
        let found = try await api.client.get("priorities") as? [String: Any]
        return ((found?["_embedded"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []).compactMap { priority in
            guard let id = priority["id"] as? Int, let name = priority["name"] as? String, priority["isActive"] as? Bool != false else { return nil }
            return (id, name)
        }
    }

    func priorities(of reference: String) async throws -> [String] { try await priorityList().map(\.name) }

    func setPriority(_ reference: String, to name: String) async throws {
        guard let priority = try await priorityList().first(where: { $0.name == name }) else { throw TaskSourceError("OpenProject has no priority \(name).") }
        try await change(reference, ["priority": ["href": "/api/v3/priorities/\(priority.id)"]])
    }

    /// Changes links of the work package, naming the version it was made on, so two people's edits don't overwrite
    /// each other.
    private func change(_ reference: String, _ links: [String: Any]) async throws {
        guard let id = OpenProjectWorkPackages.id(reference) else { throw TaskSourceError("“\(reference)” isn’t an OpenProject work package.") }
        let current = try await api.client.get("work_packages/\(id)") as? [String: Any]
        _ = try await api.client.patch("work_packages/\(id)", body: ["lockVersion": current?["lockVersion"] as? Int ?? 0, "_links": links])
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        try await api.statuses().map { TrackerOutcome(id: String($0.id), name: $0.name, isDone: $0.isClosed) }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        guard let id = OpenProjectWorkPackages.id(reference) else { throw TaskSourceError("“\(reference)” isn’t an OpenProject work package.") }
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await api.client.post("work_packages/\(id)/activities", body: ["comment": ["raw": comment]])
        }
        guard let outcome, let status = Int(outcome.id) else { return }
        // A change names the version it was made on, so two people's edits don't overwrite each other.
        let current = try await api.client.get("work_packages/\(id)") as? [String: Any]
        _ = try await api.client.patch("work_packages/\(id)", body: [
            "lockVersion": current?["lockVersion"] as? Int ?? 0,
            "_links": ["status": ["href": "/api/v3/statuses/\(status)"]],
        ])
    }
}
