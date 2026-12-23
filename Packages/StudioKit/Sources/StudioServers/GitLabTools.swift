import Foundation
import MCP
import Synchronization

/// AI Studio's own GitLab MCP server's tools, over GitLab's REST API v4 with a personal, project or group access
/// token: projects, issues, merge requests with their discussions and diffs, pipelines, jobs and their logs, files
/// and search; opening issues and MRs, commenting and approving require write access. Works with gitlab.com and any
/// self-managed GitLab, whatever its version has of GitLab's own MCP server. Without a token, or with one GitLab
/// turns down, it signs in as git does on this Mac for the same host.
public struct GitLabTools: Sendable {
    let base: URL
    let allowsWrites: Bool
    let session: URLSession
    let signIn: SignIn
    /// The GitLab's own certificate authority, from GITLAB_CA_SHA256 or GITLAB_CA_FILE.
    let trust: ServerTrust
    /// The GitLab the project's repositories are on, when it isn't `base`'s: named when the token is turned down.
    let projectHost: String?

    /// `gitPassword`: what git keeps for the host, asked once the token is missing or turned down. `session`: for tests,
    /// a stand-in for GitLab; the trust's own session when nil.
    public init(host: String, token: String, allowsWrites: Bool, projectHost: String? = nil, trust: ServerTrust = ServerTrust(),
                session: URLSession? = nil, gitPassword: (@Sendable (String) -> String?)? = nil) {
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { address = "gitlab.com" }
        if !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        base = URL(string: address + "/api/v4/") ?? URL(string: "https://gitlab.com/api/v4/")!
        let name = base.host() ?? "gitlab.com"
        let other = projectHost.flatMap { $0.lowercased() == name.lowercased() ? nil : $0.lowercased() }
        self.projectHost = other
        signIn = SignIn(token: token.trimmingCharacters(in: .whitespacesAndNewlines), host: name, projectHost: other) { gitPassword?($0) }
        self.allowsWrites = allowsWrites
        self.trust = trust
        self.session = session ?? trust.session()
    }

    static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    static let project = string("The project's path, such as group/subgroup/name, or its numeric id.")
    private static let iid = Value.object(["type": "integer", "description": "The number shown after # or !."])
    static let limit = Value.object(["type": "integer", "description": "Up to 100; 20 by default."])

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        var tools = [
            Tool(name: "gitlab_whoami", description: "The user the token belongs to.", inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "gitlab_list_projects", description: "Projects by most recent activity. For group reports pass group, compact=true and limit=100. Continue with the next page while the page is full and still in the requested period.",
                 inputSchema: KafkaTools.schema(["search": Self.string("Words in the name or path."), "limit": Self.limit,
                    "group": Self.string("Group path or ID. Include subgroups, exclude archived and shared projects."),
                    "compact": .object(["type": "boolean", "description": "Only path_with_namespace and last_activity_at."]),
                    "page": .object(["type": "integer", "minimum": 1])]), annotations: read),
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
            Tool(name: "gitlab_get_merge_request", description: "A merge request: head commit SHA, branches, state, author, reviewers, pipeline, mergeability, its description and its comments.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "iid": Self.iid], required: ["project", "iid"]), annotations: read),
            Tool(name: "gitlab_merge_request_diff", description: "A merge request's changes, file by file as unified diffs.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "iid": Self.iid], required: ["project", "iid"]), annotations: read),
            Tool(
                name: "gitlab_list_pipelines", description: "A project's pipelines, newest first; with since or until, those updated in that period.",
                inputSchema: KafkaTools.schema(ToolPeriod.schema(default: "none — the newest, whenever they ran").merging([
                    "project": Self.project, "ref": Self.string("A branch or tag."),
                    "sha": Self.string("A commit's SHA, whole or its start."),
                    "status": .object(["type": "string", "enum": ["running", "pending", "success", "failed", "canceled", "skipped", "manual"]]), "limit": Self.limit,
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
            Tool(name: "gitlab_get_pipeline", description: "A pipeline and its jobs: stage, status, duration and why a job failed.",
                 inputSchema: KafkaTools.schema(["project": Self.project, "pipeline_id": .object(["type": "integer"]),
                                                 "only_failed": .object(["type": "boolean", "description": "Only the jobs that failed."])], required: ["project", "pipeline_id"]), annotations: read),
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
        tools += Self.ciTools
        if allowsWrites {
            tools += [
                Tool(name: "gitlab_create_issue", description: "Opens an issue in a project.",
                     inputSchema: KafkaTools.schema(["project": Self.project, "title": Self.string(""), "description": Self.string("Markdown."), "labels": Self.string("Comma-separated.")],
                                                   required: ["project", "title"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
                Tool(name: "gitlab_create_merge_request", description: "Opens a merge request between existing branches of one GitLab project. Returns the MR number and web URL. Does not push, approve or merge.",
                     inputSchema: KafkaTools.schema([
                        "project": Self.project, "source_branch": Self.string("Branch containing the changes."),
                        "target_branch": Self.string("Branch to merge into."), "title": Self.string("MR title. Prefix with Draft: for a draft."),
                        "description": Self.string("Markdown."), "labels": Self.string("Comma-separated label names."),
                     ], required: ["project", "source_branch", "target_branch", "title"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
                Tool(name: "gitlab_approve_merge_request", description: "Approves a reviewed merge request as the signed-in user without merging it. Get the head SHA with gitlab_get_merge_request before reviewing the diff.",
                     inputSchema: KafkaTools.schema([
                        "project": Self.project, "iid": Self.iid, "sha": Self.string("Full head commit SHA of the reviewed revision."),
                     ], required: ["project", "iid", "sha"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
                Tool(name: "gitlab_merge_merge_request", description: "Merges a reviewed merge request immediately if GitLab permits it. Use the head SHA from gitlab_get_merge_request for the revision you reviewed.",
                     inputSchema: KafkaTools.schema([
                        "project": Self.project, "iid": Self.iid, "sha": Self.string("Full head commit SHA of the reviewed revision."),
                     ], required: ["project", "iid", "sha"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)),
                Tool(name: "gitlab_comment", description: "Adds a comment to an issue or a merge request; everyone watching it is notified.",
                     inputSchema: KafkaTools.schema([
                        "project": Self.project, "kind": .object(["type": "string", "enum": ["issue", "merge_request"]]), "iid": Self.iid, "body": Self.string("Markdown."),
                     ], required: ["project", "kind", "iid", "body"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
            ]
        }
        return tools + ForgeAction.tools(gitLab: true, writes: allowsWrites)
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let text = try ToolOutput.text(answer)
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    typealias JSON = [String: Any]

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        if let action = ForgeAction.lookup(name, gitLab: true, writes: allowsWrites) {
            return try await perform(action, Arguments(arguments))
        }
        func text(_ key: String) -> String? {
            let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        func integer(_ key: String) -> Int? {
            arguments[key]?.intValue ?? arguments[key]?.doubleValue.flatMap { Int(exactly: $0) } ?? arguments[key]?.stringValue.flatMap { Int($0.trimmingCharacters(in: .init(charactersIn: "#! "))) }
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
            return ["username": user["username"] ?? NSNull(), "name": user["name"] ?? NSNull(), "web_url": user["web_url"] ?? NSNull(),
                    "signed_in_with": signIn.current()?.label ?? "nothing (public projects only)", "gitlab": signIn.current()?.host ?? base.host() ?? ""]
                .merging(signIn.note.map { ["note": $0] } ?? [:]) { a, _ in a } as JSON
        case "gitlab_list_projects":
            var query = ["per_page": limit, "order_by": "last_activity_at", "simple": "true"]
            if let page = integer("page") { query["page"] = String(max(1, page)) }
            var path = "projects"
            if let group = text("group") {
                path = "groups/\(Self.segment(group))/projects"
                query["include_subgroups"] = "true"
                query["archived"] = "false"
                query["with_shared"] = "false"
            } else if text("search") == nil { query["membership"] = "true" }
            if let search = text("search") { query["search"] = search }
            let projects = try await list(path, query)
            if arguments["compact"]?.boolValue == true {
                return projects.map { Self.pick($0, ["path_with_namespace", "last_activity_at"]) }
            }
            return projects.map { Self.pick($0, ["id", "path_with_namespace", "description", "default_branch", "web_url", "last_activity_at"]) }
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
            for key in ["sha", "description", "merge_status", "detailed_merge_status", "has_conflicts", "changes_count", "merged_by", "merged_at"] {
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
            if let sha = text("sha") { query["sha"] = try await fullSHA(sha, in: try project()) }
            if let period = try Arguments(arguments).period() {
                query["updated_after"] = ToolPeriod.iso(period.start)
                query["updated_before"] = ToolPeriod.iso(period.end)
            }
            return try await list(try project() + "/pipelines", query).map { Self.pick($0, ["id", "status", "ref", "sha", "source", "created_at", "updated_at", "web_url"]) }
        case "gitlab_get_pipeline":
            let path = try project() + "/pipelines/\(try number("pipeline_id"))"
            var pipeline = Self.pick(try await object(path), ["id", "status", "ref", "sha", "source", "duration", "created_at", "finished_at", "web_url"])
            var jobQuery = ["per_page": "100"]
            if arguments["only_failed"]?.boolValue == true { jobQuery["scope[]"] = "failed" }
            pipeline["jobs"] = try await list(path + "/jobs", jobQuery).map { job in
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
        case "gitlab_create_merge_request" where allowsWrites:
            let path = try project() + "/merge_requests"
            let source = try required("source_branch"), target = try required("target_branch")
            guard source != target else { throw KafkaTools.Problem("Choose different source and target branches.") }
            var body: JSON = ["source_branch": source, "target_branch": target, "title": try required("title")]
            if let description = arguments["description"]?.stringValue { body["description"] = description }
            if let labels = text("labels") { body["labels"] = labels }
            let created = try await object(path, method: "POST", body: body)
            guard let iid = created["iid"] as? Int, iid > 0, let url = created["web_url"] as? String, !url.isEmpty else {
                throw KafkaTools.Problem("GitLab did not confirm the merge request number and URL. Check existing merge requests before retrying.")
            }
            return Self.mergeRequest(created)
        case "gitlab_approve_merge_request" where allowsWrites, "gitlab_merge_merge_request" where allowsWrites:
            let projectPath = try project()
            let iid = try number("iid")
            guard iid > 0 else { throw KafkaTools.Problem("Give a positive merge request iid.") }
            let sha = try required("sha").lowercased()
            guard [40, 64].contains(sha.utf8.count), sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw KafkaTools.Problem("Give the full reviewed head SHA from gitlab_get_merge_request.")
            }
            if name == "gitlab_merge_merge_request" {
                let path = projectPath + "/merge_requests/\(iid)/merge"
                let data = try await request("PUT", path, query: ["sha": sha])
                guard let raw = try? JSONSerialization.jsonObject(with: data) as? JSON,
                      raw["iid"] as? Int == iid, raw["state"] as? String == "merged" else {
                    throw KafkaTools.Problem("GitLab did not confirm the merge. Check the merge request before retrying.")
                }
                return Self.pick(raw, ["iid", "state", "web_url", "merged_at", "merge_commit_sha", "squash_commit_sha"])
            }
            let path = projectPath + "/merge_requests/\(iid)/approve"
            let data = try await request("POST", path, query: ["sha": sha])
            // Community Edition omits iid. The overall approval status can still be false after one vote.
            guard let raw = try? JSONSerialization.jsonObject(with: data) as? JSON,
                  raw["iid"] == nil || raw["iid"] as? Int == iid,
                  raw["approved"] is Bool, raw["user_has_approved"] as? Bool != false else {
                throw KafkaTools.Problem("GitLab returned an unexpected approval response. Check the merge request before retrying.")
            }
            var result = Self.pick(raw, ["approved", "approvals_required", "approvals_left", "web_url"])
            result["iid"] = iid
            result["sha"] = sha
            result["approval_recorded"] = true
            return result
        case "gitlab_comment" where allowsWrites:
            let kind = try required("kind") == "merge_request" ? "merge_requests" : "issues"
            let note = try await object(try project() + "/\(kind)/\(try number("iid"))/notes", method: "POST", body: ["body": try required("body")])
            return Self.pick(note, ["id", "created_at"])
        default:
            if let answer = try await ciAnswer(name, Arguments(arguments)) { return answer }
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    // MARK: - REST

    /// A query, its names and values escaped all but the unreserved characters.
    static func query(_ items: [String: String]) -> String {
        items.sorted { $0.key < $1.key }.map { segment($0.key) + "=" + segment($0.value) }.joined(separator: "&")
    }

    /// One path segment, slashes and all escaped, as GitLab wants a project's path or a file's.
    static func segment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? text
    }

    func request(_ method: String, _ path: String, query: [String: String] = [:], body: JSON? = nil,
                 headers: [String: String] = [:], pinned: Bool = false) async throws -> Data {
        let root = path == "graphql" ? base.deletingLastPathComponent() : base
        guard var components = URLComponents(string: root.absoluteString + path) else { throw KafkaTools.Problem("Bad path \(path).") }
        // Escaped as GitLab reads them: a `+` left bare is a space to it, and `v1.2.3+45` would match no tag.
        if !query.isEmpty { components.percentEncodedQuery = Self.query(query) }
        guard components.url != nil else { throw KafkaTools.Problem("Bad path \(path).") }
        var request = URLRequest(url: base)
        request.httpMethod = method
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let approving = method == "POST" && path.hasSuffix("/approve")
        let creatingMR = method == "POST" && path.hasSuffix("/merge_requests")
        let merging = method == "PUT" && path.hasSuffix("/merge")
        let fixedAccount = pinned || method != "GET"
        var data = Data(), status = 0
        // The token, then git's sign-in for the host: the next is tried when GitLab turns one down.
        while true {
            let way = signIn.current()
            // git's sign-in for the project's own GitLab goes there, never the token set for another host.
            var address = components
            if let host = way?.host { address.host = host }
            guard let url = address.url else { throw KafkaTools.Problem("Bad path \(path).") }
            request.url = url
            request.setValue(nil, forHTTPHeaderField: "PRIVATE-TOKEN")
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            switch way {
            case .token(let token): request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
            case .git(let password, _): request.setValue("Bearer " + password, forHTTPHeaderField: "Authorization")
            case nil: break
            }
            let answer: Data, response: URLResponse
            do {
                if fixedAccount {
                    (answer, response) = try await session.data(for: request, delegate: GitHubTools.StayPut())
                } else {
                    (answer, response) = try await ServerTrust.data(for: request, in: session)
                }
            } catch {
                if let why = trust.explain(error, host: url.host() ?? "GitLab", prefix: "GITLAB") { throw KafkaTools.Problem(why) }
                throw error
            }
            data = answer
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // Never retry an MR action under another account.
            guard status == 401, !fixedAccount else { break }
            signIn.refused(way)
            guard let next = signIn.current(), next != way else { break }
        }
        guard (200..<300).contains(status) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? JSON
            let message = object.flatMap { $0["message"] ?? $0["error_description"] ?? $0["error"] }.map { "\($0)" }
            switch status {
            case 401 where merging:
                throw KafkaTools.Problem("GitLab rejected the merge (401). Check the signed-in account. No other account was tried.")
            case 409 where merging:
                throw KafkaTools.Problem("GitLab refused the merge (409). Review the current diff and head SHA again before merging.")
            case 401 where creatingMR:
                throw KafkaTools.Problem("GitLab rejected merge request creation (401). Check the signed-in account. No other account was tried.")
            case 401 where approving:
                throw KafkaTools.Problem("GitLab rejected the approval (401). Check the signed-in reviewer and any required reauthentication in GitLab. No other account was tried.")
            case 401: throw KafkaTools.Problem(signIn.refusal(message: message))
            case 403: throw KafkaTools.Problem("GitLab refused: \(message ?? "the token's user may not do this").")
            case 409 where approving:
                throw KafkaTools.Problem("GitLab refused the approval (409). Review the current diff and head SHA again before approving.")
            case 404: throw KafkaTools.Problem("GitLab has no \(path), or the token's user can't see it.")
            default: throw KafkaTools.Problem("GitLab answered \(status)\(message.map { ": \($0)" } ?? "").")
            }
        }
        return data
    }

    func object(_ path: String, method: String = "GET", body: JSON? = nil) async throws -> JSON {
        let data = try await request(method, path, body: body)
        guard let object = try JSONSerialization.jsonObject(with: data) as? JSON else { throw KafkaTools.Problem("GitLab's answer to \(path) isn't an object.") }
        return object
    }

    func list(_ path: String, _ query: [String: String]) async throws -> [JSON] {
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

    /// A job's log without its ANSI colours, GitLab's section markers and the time and stream GitLab puts before
    /// each line when its runner writes timestamps (`2026-12-16T12:06:58.871603Z 00O+ `).
    static func plain(_ log: String) -> String {
        var text = log.replacingOccurrences(of: "(?m)^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z [0-9a-f]{2}[OE]\\+? ?", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "section_(start|end):[0-9]+:[A-Za-z0-9_.-]+(\\[[^\\]]*\\])?\r?", with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "\r\n", with: "\n")
    }
}

extension GitLabTools {
    /// How the server signs in: the token it was given, then what git keeps for the host, then — when the
    /// project's repositories are on another GitLab — git's sign-in there (a host left at gitlab.com while the
    /// project's GitLab is its own). git is asked once per host, when what came before is missing or turned down;
    /// the way that worked stays.
    final class SignIn: Sendable {
        enum Way: Sendable, Equatable {
            /// GITLAB_TOKEN, as PRIVATE-TOKEN, to the host set.
            case token(String)
            /// git's password for a host — a personal access token or an OAuth token — as a bearer token, to that host.
            case git(String, host: String)

            /// Where it goes when not the host set.
            var host: String? {
                if case .git(_, let host) = self { host } else { nil }
            }

            var label: String {
                switch self {
                case .token: "GITLAB_TOKEN"
                case .git(_, let host): "git's sign-in for \(host)"
                }
            }
        }

        private struct State {
            var ways: [Way]
            var index = 0
            /// The hosts git is still to be asked about, in order.
            var toAsk: [String]
            var gitHad: [String] = []
            /// The host set has turned something down: only then is the project's own GitLab tried.
            var refusedOnce = false
        }

        private let state: Mutex<State>
        private let hadToken: Bool
        private let host: String
        private let projectHost: String?
        private let gitPassword: @Sendable (String) -> String?

        init(token: String, host: String, projectHost: String? = nil, gitPassword: @escaping @Sendable (String) -> String?) {
            state = Mutex(State(ways: token.isEmpty ? [] : [.token(token)], toAsk: [host] + (projectHost.map { [$0] } ?? [])))
            hadToken = !token.isEmpty
            self.host = host
            self.projectHost = projectHost
            self.gitPassword = gitPassword
        }

        /// The way to sign in now; nil when there is none left — or none at all, as for public projects.
        func current() -> Way? {
            while true {
                if let way = state.withLock({ $0.index < $0.ways.count ? $0.ways[$0.index] : nil }) { return way }
                let host = host
                guard let next = state.withLock({ state -> String? in
                    guard let next = state.toAsk.first, next == host || state.refusedOnce else { return nil }
                    return state.toAsk.removeFirst()
                }) else { return nil }
                if let password = gitPassword(next) {
                    state.withLock { state in
                        state.ways.append(.git(password, host: next))
                        state.gitHad.append(next)
                    }
                }
            }
        }

        /// GitLab turned the way down — nil: asking without signing in — and the next is tried.
        func refused(_ way: Way?) {
            state.withLock { state in
                state.refusedOnce = true
                if let way, state.index < state.ways.count, state.ways[state.index] == way { state.index += 1 }
            }
        }

        /// Said when the server works through the project's GitLab, not the host set.
        var note: String? {
            guard let projectHost, current()?.host == projectHost else { return nil }
            return "GITLAB_HOST is \(host), which didn't let this in; the project's repositories are on \(projectHost), reached with git's sign-in. Set GITLAB_HOST to \(projectHost) in the server's settings."
        }

        /// Why GitLab turned every way down, and what to do.
        func refusal(message: String?) -> String {
            let gitHad = state.withLock { $0.gitHad }
            var text = hadToken ? "\(host) didn't accept GITLAB_TOKEN" : "No GITLAB_TOKEN is set"
            text += gitHad.contains(host) ? ", nor git's sign-in for \(host)" : ", and git on this Mac has no sign-in for \(host)"
            if let projectHost {
                text += gitHad.contains(projectHost) ? "; \(projectHost), where the project's repositories are, didn't accept git's sign-in either"
                    : "; git has no sign-in for \(projectHost), where the project's repositories are"
            }
            text += (message.map { " (\($0))" } ?? "") + "."
            if let projectHost { text += " Set GITLAB_HOST to \(projectHost) in the server's settings if that is the GitLab meant." }
            text += " A token with the read_api scope (api for writes) is made at https://\(projectHost ?? host)/-/user_settings/personal_access_tokens."
            return text
        }
    }
}
