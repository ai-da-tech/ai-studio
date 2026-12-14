import Foundation
import MCP

/// AI Studio's own OpenProject MCP server's tools, over OpenProject's API v3 with an API key: projects, work packages
/// with their filters, one with its activity, statuses and types; a comment, a change of status or a new work package
/// only when allowed writes.
public struct OpenProjectTools: Sendable {
    let rest: TrackerREST
    let allowsWrites: Bool

    public init(server: String, key: String, allowsWrites: Bool) throws {
        rest = try TrackerREST(name: "OpenProject", server: server, path: "/api/v3/",
                               headers: ["Authorization": "Basic " + Data("apikey:\(key)".utf8).base64EncodedString()])
        self.allowsWrites = allowsWrites
    }

    private static let id = TrackerREST.integer("The work package's number.")
    private static let project = TrackerREST.string("The project's identifier, such as shop, or its number.")

    public var tools: [Tool] {
        var tools = [
            Tool(name: "openproject_whoami", description: "The user the key belongs to.", inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "openproject_list_projects", description: "The projects: identifier, name, whether active.", inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "openproject_list_work_packages", description: "A project's work packages, last updated first; open ones unless told otherwise.",
                 inputSchema: KafkaTools.schema([
                    "project": Self.project, "open": .object(["type": "boolean", "description": "Only open ones; true by default."]),
                    "assignee": TrackerREST.string("me, a user's number, or none."), "search": TrackerREST.string("Words in the subject or text."),
                    "limit": TrackerREST.limit,
                 ], required: ["project"]), annotations: TrackerREST.read),
            Tool(name: "openproject_get_work_package", description: "A work package with its description, fields and its activity — comments and changes in order.",
                 inputSchema: KafkaTools.schema(["id": Self.id], required: ["id"]), annotations: TrackerREST.read),
            Tool(name: "openproject_reference", description: "What the numbers mean: statuses (and which close a work package), types and priorities.",
                 inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
        ]
        if allowsWrites {
            tools += [
                Tool(name: "openproject_comment", description: "Adds a comment to a work package; its watchers are notified.",
                     inputSchema: KafkaTools.schema(["id": Self.id, "text": TrackerREST.string("Markdown.")], required: ["id", "text"]), annotations: TrackerREST.write),
                Tool(name: "openproject_set_status", description: "Moves a work package to another status, by its number from openproject_reference.",
                     inputSchema: KafkaTools.schema(["id": Self.id, "status_id": TrackerREST.integer("")], required: ["id", "status_id"]), annotations: TrackerREST.write),
                Tool(name: "openproject_create_work_package", description: "Opens a work package in a project.",
                     inputSchema: KafkaTools.schema(["project": Self.project, "subject": TrackerREST.string(""), "description": TrackerREST.string("Markdown."),
                                                     "type_id": TrackerREST.integer("From openproject_reference; the project's default when not given.")],
                                                    required: ["project", "subject"]), annotations: TrackerREST.write),
            ]
        }
        return tools
    }

    public func call(_ name: String, _ values: [String: Value]) async -> CallTool.Result {
        await TrackerREST.result { try await answer(name, TrackerREST.Arguments(values: values)) }
    }

    private func answer(_ name: String, _ arguments: TrackerREST.Arguments) async throws -> Any {
        switch name {
        case "openproject_whoami":
            return Self.pick(try await rest.object("GET", "users/me"), ["id", "login", "name", "email"])
        case "openproject_list_projects":
            return Self.elements(try await rest.object("GET", "projects", query: ["pageSize": "200"])).map { Self.pick($0, ["id", "identifier", "name", "active"]) }
        case "openproject_list_work_packages":
            var filters: [[String: Any]] = []
            if arguments.values["open"]?.boolValue != false { filters.append(["status": ["operator": "o", "values": []]]) }
            switch arguments.text("assignee")?.lowercased() {
            case nil: break
            case "none": filters.append(["assignee": ["operator": "!*", "values": []]])
            case let who?: filters.append(["assignee": ["operator": "=", "values": [who]]])
            }
            if let words = arguments.text("search") { filters.append(["search": ["operator": "**", "values": [words]]]) }
            let found = try await rest.object("GET", "projects/\(TrackerREST.segment(try arguments.required("project")))/work_packages", query: [
                "filters": String(decoding: try JSONSerialization.data(withJSONObject: filters), as: UTF8.self),
                "pageSize": String(arguments.limit()), "sortBy": #"[["updatedAt","desc"]]"#,
            ])
            return Self.elements(found).map(Self.workPackage)
        case "openproject_get_work_package":
            let id = try arguments.number("id")
            var workPackage = Self.workPackage(try await rest.object("GET", "work_packages/\(id)"))
            let activities = try? await rest.object("GET", "work_packages/\(id)/activities")
            workPackage["activity"] = activities.map(Self.elements)?.map { activity -> TrackerREST.JSON in
                [
                    "user": Self.title(activity, "user"), "createdAt": activity["createdAt"] ?? NSNull(),
                    "comment": (activity["comment"] as? TrackerREST.JSON)?["raw"] ?? "",
                    "changes": (activity["details"] as? [TrackerREST.JSON] ?? []).compactMap { $0["raw"] },
                ]
            } ?? []
            return workPackage
        case "openproject_reference":
            return [
                "statuses": Self.elements(try await rest.object("GET", "statuses")).map { Self.pick($0, ["id", "name", "isClosed", "isDefault"]) },
                "types": Self.elements(try await rest.object("GET", "types")).map { Self.pick($0, ["id", "name", "isDefault"]) },
                "priorities": Self.elements(try await rest.object("GET", "priorities")).map { Self.pick($0, ["id", "name", "isDefault"]) },
            ]
        case "openproject_comment" where allowsWrites:
            let id = try arguments.number("id")
            _ = try await rest.data("POST", "work_packages/\(id)/activities", body: ["comment": ["raw": try arguments.required("text")]])
            return "Commented on #\(id)."
        case "openproject_set_status" where allowsWrites:
            let id = try arguments.number("id")
            let current = try await rest.object("GET", "work_packages/\(id)")
            _ = try await rest.data("PATCH", "work_packages/\(id)", body: [
                "lockVersion": current["lockVersion"] as? Int ?? 0,
                "_links": ["status": ["href": "/api/v3/statuses/\(try arguments.number("status_id"))"]],
            ])
            return "Moved #\(id)."
        case "openproject_create_work_package" where allowsWrites:
            var links: TrackerREST.JSON = [:]
            if let type = arguments.integer("type_id") { links["type"] = ["href": "/api/v3/types/\(type)"] }
            var body: TrackerREST.JSON = ["subject": try arguments.required("subject"), "_links": links]
            if let description = arguments.text("description") { body["description"] = ["format": "markdown", "raw": description] }
            let created = try await rest.object("POST", "projects/\(TrackerREST.segment(try arguments.required("project")))/work_packages", body: body)
            return "Opened #\(created["id"] ?? "?")."
        default:
            throw KafkaTools.Problem(name.hasPrefix("openproject_") && !allowsWrites ? "Writes are off for this server." : "No tool \(name).")
        }
    }

    static func elements(_ collection: TrackerREST.JSON) -> [TrackerREST.JSON] {
        (collection["_embedded"] as? TrackerREST.JSON)?["elements"] as? [TrackerREST.JSON] ?? []
    }

    static func pick(_ object: TrackerREST.JSON, _ keys: [String]) -> TrackerREST.JSON {
        var picked: TrackerREST.JSON = [:]
        for key in keys { picked[key] = object[key] ?? NSNull() }
        return picked
    }

    /// The title of one of the object's links: its status's name, its assignee's.
    static func title(_ object: TrackerREST.JSON, _ link: String) -> Any {
        ((object["_links"] as? TrackerREST.JSON)?[link] as? TrackerREST.JSON)?["title"] ?? NSNull()
    }

    static func workPackage(_ object: TrackerREST.JSON) -> TrackerREST.JSON {
        var workPackage = pick(object, ["id", "subject", "startDate", "dueDate", "percentageDone", "estimatedTime", "createdAt", "updatedAt"])
        workPackage["description"] = (object["description"] as? TrackerREST.JSON)?["raw"] ?? NSNull()
        for link in ["project", "type", "status", "priority", "assignee", "responsible", "author", "version", "parent"] {
            workPackage[link] = title(object, link)
        }
        return workPackage
    }
}
