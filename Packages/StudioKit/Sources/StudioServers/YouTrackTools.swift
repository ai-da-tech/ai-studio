import Foundation
import MCP

/// AI Studio's own YouTrack MCP server's tools, over YouTrack's REST API with a permanent token: projects, issues
/// found by YouTrack's own query language, an issue with its fields and comments; a comment, a command (State,
/// Assignee, Priority as typed in YouTrack's command window) or a new issue only when allowed writes.
public struct YouTrackTools: Sendable {
    let rest: TrackerREST
    let allowsWrites: Bool

    public init(server: String, token: String, allowsWrites: Bool) throws {
        rest = try TrackerREST(name: "YouTrack", server: server, path: "/api/", headers: ["Authorization": "Bearer \(token)"])
        self.allowsWrites = allowsWrites
    }

    private static let id = TrackerREST.string("The issue's id, such as OPS-12.")
    static let issueFields = "idReadable,summary,description,created,updated,resolved,project(shortName,name),reporter(login,fullName),customFields(name,value(name,login,fullName,text,presentation)),tags(name)"

    public var tools: [Tool] {
        var tools = [
            Tool(name: "youtrack_whoami", description: "The user the token belongs to.", inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "youtrack_list_projects", description: "The projects: short name, name and whether archived.",
                 inputSchema: KafkaTools.schema([:]), annotations: TrackerREST.read),
            Tool(name: "youtrack_search_issues", description: "Issues a YouTrack query finds, newest first: `project: OPS #Unresolved`, `for: me State: {In Progress}`, `#Bug updated: Today`. Each with its fields.",
                 inputSchema: KafkaTools.schema(["query": TrackerREST.string("YouTrack's query language."), "limit": TrackerREST.limit], required: ["query"]),
                 annotations: TrackerREST.read),
            Tool(name: "youtrack_get_issue", description: "An issue with its description, fields, tags, links and its comments in order.",
                 inputSchema: KafkaTools.schema(["id": Self.id], required: ["id"]), annotations: TrackerREST.read),
        ]
        if allowsWrites {
            tools += [
                Tool(name: "youtrack_comment", description: "Adds a comment to an issue; its watchers are notified.",
                     inputSchema: KafkaTools.schema(["id": Self.id, "text": TrackerREST.string("Markdown.")], required: ["id", "text"]), annotations: TrackerREST.write),
                Tool(name: "youtrack_command", description: "Applies a command to an issue, as YouTrack's command window does: `State In Progress`, `for me`, `Priority Critical`, `tag ai`. Values with spaces in braces: `State {In Review}`.",
                     inputSchema: KafkaTools.schema(["id": Self.id, "command": TrackerREST.string("The command.")], required: ["id", "command"]), annotations: TrackerREST.write),
                Tool(name: "youtrack_create_issue", description: "Opens an issue in a project.",
                     inputSchema: KafkaTools.schema(["project": TrackerREST.string("The project's short name, such as OPS."), "summary": TrackerREST.string(""),
                                                     "description": TrackerREST.string("Markdown.")], required: ["project", "summary"]),
                     annotations: TrackerREST.write),
            ]
        }
        return tools
    }

    public func call(_ name: String, _ values: [String: Value]) async -> CallTool.Result {
        await TrackerREST.result { try await answer(name, TrackerREST.Arguments(values: values)) }
    }

    private func answer(_ name: String, _ arguments: TrackerREST.Arguments) async throws -> Any {
        switch name {
        case "youtrack_whoami":
            return try await rest.object("GET", "users/me", query: ["fields": "login,fullName,email"])
        case "youtrack_list_projects":
            return try await rest.json("GET", "admin/projects", query: ["fields": "shortName,name,archived", "$top": "500"])
        case "youtrack_search_issues":
            let found = try await rest.json("GET", "issues", query: ["query": try arguments.required("query"), "fields": Self.issueFields,
                                                                     "$top": String(arguments.limit())])
            return (found as? [TrackerREST.JSON] ?? []).map(Self.issue)
        case "youtrack_get_issue":
            let id = TrackerREST.segment(try arguments.required("id"))
            var issue = Self.issue(try await rest.object("GET", "issues/\(id)", query: ["fields": Self.issueFields + ",links(direction,linkType(name),issues(idReadable,summary))"]))
            let comments = try? await rest.json("GET", "issues/\(id)/comments", query: ["fields": "text,created,author(login,fullName)", "$top": "100"])
            issue["comments"] = (comments as? [TrackerREST.JSON] ?? []).map { comment in
                ["author": ((comment["author"] as? TrackerREST.JSON)?["fullName"]) ?? NSNull(), "created": Self.date(comment["created"]), "text": comment["text"] ?? ""]
            }
            return issue
        case "youtrack_comment" where allowsWrites:
            let id = TrackerREST.segment(try arguments.required("id"))
            _ = try await rest.json("POST", "issues/\(id)/comments", body: ["text": try arguments.required("text")])
            return "Commented on \(try arguments.required("id"))."
        case "youtrack_command" where allowsWrites:
            let id = try arguments.required("id")
            _ = try await rest.json("POST", "commands", body: ["query": try arguments.required("command"), "issues": [["idReadable": id]]])
            return "Applied to \(id)."
        case "youtrack_create_issue" where allowsWrites:
            let projects = try await rest.json("GET", "admin/projects", query: ["fields": "id,shortName", "$top": "500"]) as? [TrackerREST.JSON] ?? []
            let wanted = try arguments.required("project")
            guard let project = projects.first(where: { ($0["shortName"] as? String)?.caseInsensitiveCompare(wanted) == .orderedSame })?["id"] else {
                throw KafkaTools.Problem("YouTrack has no project \(wanted).")
            }
            var body: TrackerREST.JSON = ["project": ["id": project], "summary": try arguments.required("summary")]
            if let description = arguments.text("description") { body["description"] = description }
            let created = try await rest.object("POST", "issues", query: ["fields": "idReadable"], body: body)
            return "Opened \(created["idReadable"] as? String ?? "the issue")."
        default:
            throw KafkaTools.Problem(name.hasPrefix("youtrack_") && !allowsWrites ? "Writes are off for this server." : "No tool \(name).")
        }
    }

    /// An issue's fields flattened: each custom field as its value's name.
    static func issue(_ object: TrackerREST.JSON) -> TrackerREST.JSON {
        var issue: TrackerREST.JSON = [
            "id": object["idReadable"] ?? NSNull(), "summary": object["summary"] ?? NSNull(), "description": object["description"] ?? NSNull(),
            "project": (object["project"] as? TrackerREST.JSON)?["shortName"] ?? NSNull(), "created": date(object["created"]),
            "updated": date(object["updated"]), "resolved": date(object["resolved"]),
            "reporter": (object["reporter"] as? TrackerREST.JSON)?["fullName"] ?? NSNull(),
            "tags": (object["tags"] as? [TrackerREST.JSON] ?? []).compactMap { $0["name"] },
        ]
        for field in object["customFields"] as? [TrackerREST.JSON] ?? [] {
            guard let name = field["name"] as? String else { continue }
            issue[name] = value(field["value"])
        }
        if let links = object["links"] as? [TrackerREST.JSON] {
            issue["links"] = links.compactMap { link -> TrackerREST.JSON? in
                let issues = (link["issues"] as? [TrackerREST.JSON] ?? []).compactMap { $0["idReadable"] }
                guard !issues.isEmpty else { return nil }
                return ["type": (link["linkType"] as? TrackerREST.JSON)?["name"] ?? NSNull(), "direction": link["direction"] ?? NSNull(), "issues": issues]
            }
        }
        return issue
    }

    static func value(_ value: Any?) -> Any {
        if let list = value as? [Any] { return list.map { self.value($0) } }
        if let object = value as? TrackerREST.JSON {
            return object["fullName"] ?? object["name"] ?? object["presentation"] ?? object["text"] ?? object["login"] ?? NSNull()
        }
        return value ?? NSNull()
    }

    /// YouTrack's milliseconds as ISO 8601.
    static func date(_ value: Any?) -> Any {
        guard let milliseconds = value as? Double else { return NSNull() }
        return Date(timeIntervalSince1970: milliseconds / 1000).formatted(.iso8601)
    }
}

extension TrackerREST {
    static func segment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? text
    }
}
