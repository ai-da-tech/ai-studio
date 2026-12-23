import Foundation
import MCP

/// Operations shared by the two built-in Git hosts. The same allowlist drives discovery and dispatch.
enum ForgeAction: String, CaseIterable {
    case close, reopen, reviewers = "set_reviewers", comment = "comment_on_line"
    case changes = "request_changes", discussions = "review_threads", resolve = "resolve_thread"
    case retry = "retry_failed_jobs", cancel = "cancel_pipeline", auto = "enable_auto_merge"
    case retryJob = "retry_job", playJob = "play_job", start = "create_pipeline"
    case tag = "create_tag", release = "create_release", checks = "review_status"

    var readOnly: Bool { self == .discussions || self == .checks }
    var needsRequest: Bool { ![.retry, .cancel, .retryJob, .playJob, .start, .tag, .release].contains(self) }

    private func available(_ lab: Bool, writes: Bool) -> Bool {
        (writes || readOnly) && (lab || self != .playJob)
    }

    func name(_ lab: Bool) -> String {
        if self == .start && !lab { return "github_dispatch_workflow" }
        let suffix = self == .close || self == .reopen ? (lab ? "_merge_request" : "_pull_request") : ""
        return (lab ? "gitlab_" : "github_") + rawValue + suffix
    }

    static func lookup(_ name: String, gitLab: Bool, writes: Bool) -> Self? {
        allCases.first { $0.available(gitLab, writes: writes) && $0.name(gitLab) == name }
    }

    static func tools(gitLab lab: Bool, writes: Bool) -> [Tool] {
        allCases.compactMap { action in
            guard action.available(lab, writes: writes) else { return nil }
            let number: Value = .object(["type": "integer", "minimum": 1])
            var fields: [String: Value] = lab ? ["project": GitLabTools.project] : ["repo": GitHubTools.repo]
            var required = lab ? ["project"] : []
            func field(_ key: String, _ schema: Value) {
                fields[key] = schema
                required.append(key)
            }
            if action.needsRequest { field(lab ? "iid" : "pull_request", number) }
            if [.comment, .auto, .changes, .tag].contains(action) {
                field("sha", GitLabTools.string("Full commit SHA, the reviewed head for a PR or MR."))
            }
            let description: String
            let parameters: Value = .object(["type": "object", "additionalProperties": .object(["type": "string"]),
                                             "description": "Optional name to string value map. Do not pass secrets."])
            switch action {
            case .retryJob:
                description = lab ? "Retry one GitLab CI job." : "Re-run one Actions job and its dependent jobs. Requires Actions write permission."
                field("job_id", number)
            case .playJob:
                description = "Start a manual GitLab CI job. May deploy changes."
                field("job_id", number)
                fields["variables"] = parameters
            case .start:
                description = lab ? "Create a GitLab pipeline on a branch or tag." : "Trigger a workflow configured for workflow_dispatch. Requires Actions write permission."
                field("ref", GitLabTools.string("Branch or tag name."))
                if !lab { field("workflow_id", GitLabTools.string("Workflow filename or numeric ID as a string.")) }
                fields[lab ? "variables" : "inputs"] = parameters
            case .close: description = "Close without merging."
            case .reopen: description = "Reopen a closed request."
            case .reviewers:
                description = lab ? "Replace the reviewer list with these numeric user IDs." : "Request reviews from these GitHub logins."
                field("reviewers", .object(["type": "array", "minItems": 1, "items": lab ? number : .object(["type": "string"])]))
            case .comment:
                description = "Start a discussion on a line on the new side of the reviewed diff."
                field("path", GitLabTools.string("New file path."))
                field("line", number)
                field("body", GitLabTools.string("Comment in Markdown."))
                if lab { fields["old_path"] = GitLabTools.string("Previous path for a renamed file.") }
            case .changes:
                description = lab ? "Request changes on the MR. Leave feedback in a separate discussion first." : "Submit a changes-requested review."
                if !lab { field("body", GitLabTools.string("Explain the requested changes.")) }
            case .discussions:
                description = "List inline review threads with resolution state, file and line."
                fields[lab ? "page" : "after"] = lab ? number : GitLabTools.string("End cursor from the preceding page.")
            case .resolve:
                description = "Resolve a discussion belonging to this request."
                field("thread_id", GitLabTools.string("Thread ID from review_threads."))
            case .checks: description = "Show mergeability, approval status and CI for the current revision."
            case .retry, .cancel:
                description = action == .retry ? "Retry failed jobs in this run." : "Cancel this pipeline or workflow run."
                field(lab ? "pipeline_id" : "run_id", number)
            case .auto: description = "Enable automatic merging after required checks. May merge immediately if already eligible."
            case .tag, .release:
                field("tag", GitLabTools.string("Tag name without refs/tags/."))
                if action == .tag { description = "Create a tag at the exact commit." }
                else {
                    description = "Publish a release from an existing tag."
                    field("title", GitLabTools.string("Release title."))
                    field("body", GitLabTools.string("Release notes in Markdown."))
                }
            }
            return Tool(name: action.name(lab), description: description,
                        inputSchema: KafkaTools.schema(fields, required: required),
                        annotations: .init(readOnlyHint: action.readOnly, destructiveHint: !action.readOnly,
                                           idempotentHint: action.readOnly, openWorldHint: true))
        }
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KafkaTools.Problem("Unexpected response from the Git server.")
        }
        return json
    }

    static func graphResult(_ data: Data, _ key: String) throws -> [String: Any] {
        let json = try object(data)
        let result = (json["data"] as? [String: Any])?[key] as? [String: Any]
        let messages = (json["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
        let errors = messages + (result?["errors"] as? [String] ?? [])
        guard errors.isEmpty, let result else {
            throw KafkaTools.Problem(errors.isEmpty ? "No GraphQL result for \(key)." : errors.joined(separator: "\n"))
        }
        return result
    }
}

extension GitLabTools.Arguments {
    func parameters(_ key: String) throws -> [String: String] {
        guard let input = values[key] else { return [:] }
        guard case .object(let pairs) = input else { throw KafkaTools.Problem("Give an object for \(key).") }
        var result: [String: String] = [:]
        for (name, value) in pairs {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, case .string(let text) = value else {
                throw KafkaTools.Problem("Use nonempty names and string values for \(key).")
            }
            result[name] = text
        }
        return result
    }

    func positive(_ key: String) throws -> Int {
        guard let n = values[key]?.intValue ?? values[key]?.doubleValue.flatMap({ Int(exactly: $0) }), n > 0 else {
            throw KafkaTools.Problem("Give a positive integer for \(key).")
        }
        return n
    }

    func commitSHA(gitLab: Bool) throws -> String {
        let sha = try required("sha").lowercased()
        guard (sha.count == 40 || gitLab && sha.count == 64), sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw KafkaTools.Problem("Give a full commit SHA.")
        }
        return sha
    }

    func pathID(_ key: String) throws -> String {
        let id = try required(key)
        guard id != ".", id != ".." else { throw KafkaTools.Problem("Invalid \(key).") }
        return GitLabTools.segment(id)
    }
}
