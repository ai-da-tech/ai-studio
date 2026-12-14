import Foundation
import MCP

/// AI Studio's own Redmine MCP server's tools, over Redmine's REST API with a user's API key: projects, issues with
/// their filters, an issue with its journal, statuses, trackers and the project's members; a note, a change of
/// status, assignee or done ratio, or a new issue only when allowed writes.
public struct RedmineTools: Sendable {
    let rest: TrackerREST
    let allowsWrites: Bool

    public init(server: String, key: String, allowsWrites: Bool) throws {
        rest = try TrackerREST(name: "Redmine", server: server, path: "/", headers: ["X-Redmine-API-Key": key])
        self.allowsWrites = allowsWrites
    }

    private static let id = TrackerREST.integer("The issue's number.")
    private static let project = TrackerREST.string("The project's identifier, such as shop, or its number.")

    public var tools: [Tool] {
        var tools = [
            Tool(name: "redmine_whoami", description: "The user the key belongs to.", inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "redmine_list_projects", description: "The projects: identifier, name, parent.", inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "redmine_list_issues", description: "A project's issues, last updated first; open ones unless told otherwise.",
                 inputSchema: KafkaTools.schema([
                    "project": Self.project, "status": TrackerREST.string("open, closed, *, or a status number."),
                    "assigned_to": TrackerREST.string("me, a user's number, or !* for nobody's."), "subject": TrackerREST.string("Words in the subject."),
                    "limit": TrackerREST.limit,
                 ]), annotations: TrackerREST.read),
            Tool(name: "redmine_get_issue", description: "An issue with its description, fields, relations, children and its journal — notes and changes in order.",
                 inputSchema: KafkaTools.schema(["id": Self.id], required: ["id"]), annotations: TrackerREST.read),
            Tool(name: "redmine_reference", description: "What the numbers mean: statuses (and which close an issue), trackers, priorities, and a project's members.",
                 inputSchema: KafkaTools.schema(["project": Self.project]), annotations: TrackerREST.read),
        ]
        if allowsWrites {
            tools += [
                Tool(name: "redmine_update_issue", description: "Adds a note to an issue and changes what is given: status, assignee, done ratio. Watchers are notified.",
                     inputSchema: KafkaTools.schema([
                        "id": Self.id, "notes": TrackerREST.string("Textile or Markdown, as the server is set."), "status_id": TrackerREST.integer("From redmine_reference."),
                        "assigned_to_id": TrackerREST.integer("A member's number."), "done_ratio": TrackerREST.integer("0–100."),
                     ], required: ["id"]), annotations: TrackerREST.write),
                Tool(name: "redmine_create_issue", description: "Opens an issue in a project.",
                     inputSchema: KafkaTools.schema(["project": Self.project, "subject": TrackerREST.string(""), "description": TrackerREST.string(""),
                                                     "tracker_id": TrackerREST.integer("From redmine_reference; the project's first when not given.")],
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
        case "redmine_whoami":
            return (try await rest.object("GET", "users/current.json"))["user"] ?? [:]
        case "redmine_list_projects":
            let found = try await rest.object("GET", "projects.json", query: ["limit": "100"])
            return (found["projects"] as? [TrackerREST.JSON] ?? []).map { Self.pick($0, ["id", "identifier", "name", "parent", "status"]) }
        case "redmine_list_issues":
            var query = ["limit": String(arguments.limit()), "sort": "updated_on:desc", "status_id": arguments.text("status") ?? "open"]
            if let project = arguments.text("project") { query["project_id"] = project }
            if let who = arguments.text("assigned_to") { query["assigned_to_id"] = who }
            if let words = arguments.text("subject") { query["subject"] = "~" + words }
            let found = try await rest.object("GET", "issues.json", query: query)
            return (found["issues"] as? [TrackerREST.JSON] ?? []).map(Self.issue)
        case "redmine_get_issue":
            let id = try arguments.number("id")
            let found = try await rest.object("GET", "issues/\(id).json", query: ["include": "journals,relations,children,watchers"])
            guard let object = found["issue"] as? TrackerREST.JSON else { throw KafkaTools.Problem("Redmine sent no issue \(id).") }
            var issue = Self.issue(object)
            issue["relations"] = object["relations"] ?? NSNull()
            issue["children"] = (object["children"] as? [TrackerREST.JSON] ?? []).map { Self.pick($0, ["id", "subject"]) }
            issue["journal"] = (object["journals"] as? [TrackerREST.JSON] ?? []).map { entry in
                [
                    "user": (entry["user"] as? TrackerREST.JSON)?["name"] ?? NSNull(), "created_on": entry["created_on"] ?? NSNull(),
                    "notes": entry["notes"] ?? "", "changes": (entry["details"] as? [TrackerREST.JSON] ?? []).map { Self.pick($0, ["name", "old_value", "new_value"]) },
                ]
            }
            return issue
        case "redmine_reference":
            var reference: TrackerREST.JSON = [:]
            reference["statuses"] = (try await rest.object("GET", "issue_statuses.json"))["issue_statuses"] ?? []
            reference["trackers"] = ((try await rest.object("GET", "trackers.json"))["trackers"] as? [TrackerREST.JSON] ?? []).map { Self.pick($0, ["id", "name"]) }
            reference["priorities"] = (try? await rest.object("GET", "enumerations/issue_priorities.json"))?["issue_priorities"] ?? []
            if let project = arguments.text("project") {
                let members = try await rest.object("GET", "projects/\(TrackerREST.segment(project))/memberships.json", query: ["limit": "100"])
                reference["members"] = (members["memberships"] as? [TrackerREST.JSON] ?? []).compactMap { $0["user"] }
            }
            return reference
        case "redmine_update_issue" where allowsWrites:
            let id = try arguments.number("id")
            var change: TrackerREST.JSON = [:]
            if let notes = arguments.text("notes") { change["notes"] = notes }
            for key in ["status_id", "assigned_to_id", "done_ratio"] { if let value = arguments.integer(key) { change[key] = value } }
            guard !change.isEmpty else { throw KafkaTools.Problem("Give notes or something to change.") }
            _ = try await rest.data("PUT", "issues/\(id).json", body: ["issue": change])
            return "Updated #\(id)."
        case "redmine_create_issue" where allowsWrites:
            var issue: TrackerREST.JSON = ["project_id": try arguments.required("project"), "subject": try arguments.required("subject")]
            if let description = arguments.text("description") { issue["description"] = description }
            if let tracker = arguments.integer("tracker_id") { issue["tracker_id"] = tracker }
            let created = try await rest.object("POST", "issues.json", body: ["issue": issue])
            return "Opened #\((created["issue"] as? TrackerREST.JSON)?["id"] ?? "?")."
        default:
            throw KafkaTools.Problem(name.hasPrefix("redmine_") && !allowsWrites ? "Writes are off for this server." : "No tool \(name).")
        }
    }

    static func pick(_ object: TrackerREST.JSON, _ keys: [String]) -> TrackerREST.JSON {
        var picked: TrackerREST.JSON = [:]
        for key in keys { picked[key] = object[key].map(flatten) ?? NSNull() }
        return picked
    }

    /// A `{id, name}` as its name.
    static func flatten(_ value: Any) -> Any {
        (value as? TrackerREST.JSON)?["name"] ?? value
    }

    static func issue(_ object: TrackerREST.JSON) -> TrackerREST.JSON {
        var issue = pick(object, ["id", "subject", "description", "project", "tracker", "status", "priority", "author", "assigned_to", "category",
                                  "fixed_version", "parent", "start_date", "due_date", "done_ratio", "estimated_hours", "created_on", "updated_on", "closed_on"])
        for field in object["custom_fields"] as? [TrackerREST.JSON] ?? [] {
            if let name = field["name"] as? String { issue[name] = field["value"] ?? NSNull() }
        }
        return issue
    }
}
