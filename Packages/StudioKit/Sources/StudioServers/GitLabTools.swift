import Foundation
import MCP

/// AI Studio's own GitLab MCP server's tools, over GitLab's REST API v4 with a personal, project or group access
/// token: projects, issues, merge requests with their discussions and diffs, pipelines, jobs and their logs, files
/// and search; a new issue or a comment only when the server is allowed writes. Works with gitlab.com and any
/// self-managed GitLab, whatever its version has of GitLab's own MCP server.
public struct GitLabTools: Sendable {
    let base: URL
    let token: String
    let allowsWrites: Bool
    let session: URLSession

    public init(host: String, token: String, allowsWrites: Bool) {
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { address = "gitlab.com" }
        if !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        base = URL(string: address + "/api/v4/") ?? URL(string: "https://gitlab.com/api/v4/")!
        self.token = token
        self.allowsWrites = allowsWrites
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        session = URLSession(configuration: configuration)
    }

    private static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    private static let project = string("The project's path, such as group/subgroup/name, or its numeric id.")
    private static let iid = Value.object(["type": "integer", "description": "The number shown after # or !."])
    private static let limit = Value.object(["type": "integer", "description": "Up to 100; 20 by default."])

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        var tools = [
            Tool(name: "gitlab_whoami", description: "The user the token belongs to.", inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "gitlab_list_projects", description: "Projects you are a member of, most recently active first; or those matching a search.",
                 inputSchema: KafkaTools.schema(["search": Self.string("Words in the name or path."), "limit": Self.limit]), annotations: read),
            Tool(
                name: "gitlab_list_issues", description: "Issues of a project, or of every project you can see when none is given.",
                inputSchema: KafkaTools.schema([
                    "project": Self.project, "state": .object(["type": "string", "enum": ["opened", "closed", "all"]]),
                    "labels": Self.string("Comma-separated; issues with all of them."), "search": Self.string("Words in the title or description."),
                    "assigned_to_me": .object(["type": "boolean"]), "limit": Self.limit,
                ]),
                annotations: read
            ),
            Tool(name: "gitlab_get_issue", description: "An issue with its description and its comments in order.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "iid": Self.iid], required: ["project", "iid"]), annotations: read),
            Tool(
                name: "gitlab_list_merge_requests", description: "Merge requests of a project, or of every project you can see when none is given.",
                inputSchema: KafkaTools.schema([
                    "project": Self.project, "state": .object(["type": "string", "enum": ["opened", "closed", "merged", "all"]]),
                    "scope": .object(["type": "string", "enum": ["created_by_me", "assigned_to_me", "all"], "description": "Without a project: all by default."]),
                    "search": Self.string("Words in the title or description."), "limit": Self.limit,
                ]),
                annotations: read
            ),
            Tool(name: "gitlab_get_merge_request", description: "A merge request: branches, state, author, reviewers, pipeline, mergeability, its description and its comments.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "iid": Self.iid], required: ["project", "iid"]), annotations: read),
            Tool(name: "gitlab_merge_request_diff", description: "A merge request's changes, file by file as unified diffs.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "iid": Self.iid], required: ["project", "iid"]), annotations: read),
            Tool(
                name: "gitlab_list_pipelines", description: "A project's pipelines, newest first.",
                inputSchema: KafkaTools.schema([
                    "project": Self.project, "ref": Self.string("A branch or tag."),
                    "status": .object(["type": "string", "enum": ["running", "pending", "success", "failed", "canceled", "skipped", "manual"]]), "limit": Self.limit,
                ], required: ["project"]),
                annotations: read
            ),
            Tool(name: "gitlab_get_pipeline", description: "A pipeline and its jobs: stage, status, duration and why a job failed.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "pipeline_id": .object(["type": "integer"])], required: ["project", "pipeline_id"]), annotations: read),
            Tool(
                name: "gitlab_job_log", description: "The end of a job's log, colour codes removed.",
                inputSchema: KafkaTools.schema([
                    "project": Self.project, "job_id": .object(["type": "integer"]),
                    "lines": .object(["type": "integer", "description": "The last so many lines, up to 2000; 200 by default."]),
                ], required: ["project", "job_id"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_read_file", description: "A file of a project's repository.",
                inputSchema: KafkaTools.schema(["project": Self.project, "path": Self.string("Such as src/main.go."), "ref": Self.string("A branch, tag or commit; the default branch when empty.")],
                                              required: ["project", "path"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_search", description: "Searches one project, or every project you can see: code, issues, merge requests or commits.",
                inputSchema: KafkaTools.schema([
                    "search": Self.string("What to find."), "project": Self.project,
                    "scope": .object(["type": "string", "enum": ["blobs", "issues", "merge_requests", "commits"], "description": "blobs (code) by default; code across all projects needs advanced search."]),
                    "limit": Self.limit,
                ], required: ["search"]),
                annotations: read
            ),
        ]
        if allowsWrites {
            tools += [
                Tool(name: "gitlab_create_issue", description: "Opens an issue in a project.",
                     inputSchema: KafkaTools.schema(["project": Self.project, "title": Self.string(""), "description": Self.string("Markdown."), "labels": Self.string("Comma-separated.")],
                                                   required: ["project", "title"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
                Tool(name: "gitlab_comment", description: "Adds a comment to an issue or a merge request; everyone watching it is notified.",
                     inputSchema: KafkaTools.schema([
                        "project": Self.project, "kind": .object(["type": "string", "enum": ["issue", "merge_request"]]), "iid": Self.iid, "body": Self.string("Markdown."),
                     ], required: ["project", "kind", "iid", "body"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
            ]
        }
        return tools
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let text: String
            if let answer = answer as? String {
                text = answer
            } else {
                let data = try JSONSerialization.data(withJSONObject: answer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                text = String(decoding: data, as: UTF8.self)
            }
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    typealias JSON = [String: Any]

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        func text(_ key: String) -> String? {
            let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        func integer(_ key: String) -> Int? {
            arguments[key]?.intValue ?? arguments[key]?.doubleValue.map { Int($0) } ?? arguments[key]?.stringValue.flatMap { Int($0.trimmingCharacters(in: .init(charactersIn: "#! "))) }
        }
        func required(_ key: String) throws -> String {
            guard let value = text(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }
        func number(_ key: String) throws -> Int {
            guard let value = integer(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }
        func project() throws -> String { "projects/" + Self.segment(try required("project")) }
        let limit = String(min(100, max(1, integer("limit") ?? 20)))

        switch name {
        case "gitlab_whoami":
            let user = try await object("user")
            return ["username": user["username"] ?? NSNull(), "name": user["name"] ?? NSNull(), "web_url": user["web_url"] ?? NSNull()] as JSON
        case "gitlab_list_projects":
            var query = ["per_page": limit, "order_by": "last_activity_at", "simple": "true"]
            if let search = text("search") { query["search"] = search } else { query["membership"] = "true" }
            return try await list("projects", query).map { Self.pick($0, ["id", "path_with_namespace", "description", "default_branch", "web_url", "last_activity_at"]) }
        case "gitlab_list_issues":
            var query = ["per_page": limit, "state": text("state") ?? "opened", "order_by": "updated_at"]
            if let labels = text("labels") { query["labels"] = labels }
            if let search = text("search") { query["search"] = search }
            if arguments["assigned_to_me"]?.boolValue == true { query["scope"] = "assigned_to_me" } else if text("project") == nil { query["scope"] = "all" }
            let path = text("project") == nil ? "issues" : try project() + "/issues"
            return try await list(path, query).map(Self.issue)
        case "gitlab_get_issue":
            let path = try project() + "/issues/\(try number("iid"))"
            let raw = try await object(path)
            var issue = Self.issue(raw)
            issue["description"] = raw["description"] ?? NSNull()
            issue["comments"] = await comments(path)
            return issue
        case "gitlab_list_merge_requests":
            var query = ["per_page": limit, "state": text("state") ?? "opened", "order_by": "updated_at"]
            if let search = text("search") { query["search"] = search }
            if let scope = text("scope") { query["scope"] = scope } else if text("project") == nil { query["scope"] = "all" }
            let path = text("project") == nil ? "merge_requests" : try project() + "/merge_requests"
            return try await list(path, query).map(Self.mergeRequest)
        case "gitlab_get_merge_request":
            let path = try project() + "/merge_requests/\(try number("iid"))"
            let raw = try await object(path)
            var request = Self.mergeRequest(raw)
            for key in ["description", "merge_status", "detailed_merge_status", "has_conflicts", "changes_count", "merged_by", "merged_at"] {
                if let value = raw[key] { request[key] = Self.flatten(value) }
            }
            if let pipeline = raw["head_pipeline"] as? JSON { request["pipeline"] = Self.pick(pipeline, ["id", "status", "web_url"]) }
            request["reviewers"] = (raw["reviewers"] as? [JSON])?.compactMap { $0["username"] } ?? []
            request["comments"] = await comments(path)
            return request
        case "gitlab_merge_request_diff":
            let path = try project() + "/merge_requests/\(try number("iid"))/diffs"
            let files = try await list(path, ["per_page": "100"])
            var out: [String] = []
            var size = 0
            for file in files {
                let old = file["old_path"] as? String ?? "", new = file["new_path"] as? String ?? ""
                var head = "diff --git a/\(old) b/\(new)"
                if file["new_file"] as? Bool == true { head += "\nnew file" }
                if file["deleted_file"] as? Bool == true { head += "\ndeleted file" }
                if file["renamed_file"] as? Bool == true { head += "\nrenamed from \(old)" }
                let diff = file["diff"] as? String ?? ""
                let entry = head + "\n--- a/\(old)\n+++ b/\(new)\n" + (diff.isEmpty ? "(binary or too large to show)\n" : diff)
                size += entry.utf8.count
                if size > 200_000 {
                    out.append("… \(files.count - out.count) more files not shown: the diff is over 200 KB.")
                    break
                }
                out.append(entry)
            }
            return out.isEmpty ? "No changes." : out.joined(separator: "\n")
        case "gitlab_list_pipelines":
            var query = ["per_page": limit]
            if let ref = text("ref") { query["ref"] = ref }
            if let status = text("status") { query["status"] = status }
            return try await list(try project() + "/pipelines", query).map { Self.pick($0, ["id", "status", "ref", "sha", "source", "created_at", "updated_at", "web_url"]) }
        case "gitlab_get_pipeline":
            let path = try project() + "/pipelines/\(try number("pipeline_id"))"
            var pipeline = Self.pick(try await object(path), ["id", "status", "ref", "sha", "source", "duration", "created_at", "finished_at", "web_url"])
            pipeline["jobs"] = try await list(path + "/jobs", ["per_page": "100"]).map { job in
                var entry = Self.pick(job, ["id", "name", "stage", "status", "duration", "failure_reason", "allow_failure", "web_url"])
                if entry["failure_reason"] == nil { entry.removeValue(forKey: "failure_reason") }
                return entry
            }
            return pipeline
        case "gitlab_job_log":
            let data = try await request("GET", try project() + "/jobs/\(try number("job_id"))/trace")
            let lines = min(2000, max(1, integer("lines") ?? 200))
            let log = Self.plain(String(decoding: data, as: UTF8.self))
            let all = log.split(separator: "\n", omittingEmptySubsequences: false)
            let head = all.count > lines ? ["… \(all.count - lines) earlier lines"] : []
            return (head + all.suffix(lines).map(String.init)).joined(separator: "\n")
        case "gitlab_read_file":
            var query: [String: String] = [:]
            if let ref = text("ref") { query["ref"] = ref }
            let data = try await request("GET", try project() + "/repository/files/" + Self.segment(try required("path")) + "/raw", query: query)
            if data.count > 500_000 { return "The file is \(data.count) bytes; only the first 500 KB:\n" + String(decoding: data.prefix(500_000), as: UTF8.self) }
            return String(data: data, encoding: .utf8) ?? "A binary file of \(data.count) bytes."
        case "gitlab_search":
            let scope = text("scope") ?? "blobs"
            let path = text("project") == nil ? "search" : try project() + "/search"
            let found = try await list(path, ["scope": scope, "search": try required("search"), "per_page": limit])
            switch scope {
            case "blobs": return found.map { Self.pick($0, ["project_id", "path", "ref", "startline", "data"]) }
            case "issues": return found.map(Self.issue)
            case "merge_requests": return found.map(Self.mergeRequest)
            default: return found.map { Self.pick($0, ["id", "short_id", "title", "author_name", "created_at", "web_url"]) }
            }
        case "gitlab_create_issue" where allowsWrites:
            var body: JSON = ["title": try required("title")]
            if let description = text("description") { body["description"] = description }
            if let labels = text("labels") { body["labels"] = labels }
            return Self.issue(try await object(try project() + "/issues", method: "POST", body: body))
        case "gitlab_comment" where allowsWrites:
            let kind = try required("kind") == "merge_request" ? "merge_requests" : "issues"
            let note = try await object(try project() + "/\(kind)/\(try number("iid"))/notes", method: "POST", body: ["body": try required("body")])
            return Self.pick(note, ["id", "created_at"])
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    // MARK: - REST

    /// One path segment, slashes and all escaped, as GitLab wants a project's path or a file's.
    static func segment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? text
    }

    private func request(_ method: String, _ path: String, query: [String: String] = [:], body: JSON? = nil) async throws -> Data {
        guard var components = URLComponents(string: base.absoluteString + path) else { throw KafkaTools.Problem("Bad path \(path).") }
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw KafkaTools.Problem("Bad path \(path).") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? JSON
            let message = object.flatMap { $0["message"] ?? $0["error_description"] ?? $0["error"] }.map { "\($0)" }
            switch status {
            case 401: throw KafkaTools.Problem("GitLab didn't accept the token\(message.map { ": \($0)" } ?? ""). It needs the read_api scope, and api for writes.")
            case 403: throw KafkaTools.Problem("GitLab refused: \(message ?? "the token's user may not do this").")
            case 404: throw KafkaTools.Problem("GitLab has no \(path), or the token's user can't see it.")
            default: throw KafkaTools.Problem("GitLab answered \(status)\(message.map { ": \($0)" } ?? "").")
            }
        }
        return data
    }

    private func object(_ path: String, method: String = "GET", body: JSON? = nil) async throws -> JSON {
        let data = try await request(method, path, body: body)
        guard let object = try JSONSerialization.jsonObject(with: data) as? JSON else { throw KafkaTools.Problem("GitLab's answer to \(path) isn't an object.") }
        return object
    }

    private func list(_ path: String, _ query: [String: String]) async throws -> [JSON] {
        let data = try await request("GET", path, query: query)
        guard let list = try JSONSerialization.jsonObject(with: data) as? [JSON] else { throw KafkaTools.Problem("GitLab's answer to \(path) isn't a list.") }
        return list
    }

    /// The comments, or why they couldn't be read: the rest is worth having without them.
    private func comments(_ path: String) async -> Any {
        do {
            return try await notes(path)
        } catch {
            return "Not read: \(error.localizedDescription)"
        }
    }

    /// Comments by people in order, system notes (label and status changes) left out.
    private func notes(_ path: String) async throws -> [JSON] {
        try await list(path + "/notes", ["sort": "asc", "order_by": "created_at", "per_page": "100"])
            .filter { $0["system"] as? Bool != true }
            .map { ["author": ($0["author"] as? JSON)?["username"] ?? NSNull(), "created_at": $0["created_at"] ?? NSNull(), "body": $0["body"] ?? ""] }
    }

    // MARK: - Shapes

    static func pick(_ object: JSON, _ keys: [String]) -> JSON {
        var picked: JSON = [:]
        for key in keys { picked[key] = object[key].map(flatten) ?? NSNull() }
        return picked
    }

    /// A user as their username, the rest as it came.
    static func flatten(_ value: Any) -> Any {
        if let user = value as? JSON, let username = user["username"] { return username }
        return value
    }

    static func issue(_ object: JSON) -> JSON {
        var issue = pick(object, ["iid", "title", "state", "labels", "author", "created_at", "updated_at", "web_url"])
        issue["assignees"] = (object["assignees"] as? [JSON])?.compactMap { $0["username"] } ?? []
        if let references = object["references"] as? JSON, let full = references["full"] { issue["reference"] = full }
        return issue
    }

    static func mergeRequest(_ object: JSON) -> JSON {
        var request = pick(object, ["iid", "title", "state", "draft", "source_branch", "target_branch", "author", "created_at", "updated_at", "web_url"])
        if let references = object["references"] as? JSON, let full = references["full"] { request["reference"] = full }
        return request
    }

    /// A job's log without its ANSI colours and GitLab's section markers.
    static func plain(_ log: String) -> String {
        var text = log.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "section_(start|end):[0-9]+:[A-Za-z0-9_.-]+(\\[[^\\]]*\\])?\r?", with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "\r\n", with: "\n")
    }
}
