import Foundation
import MCP

extension GitLabTools {
    func perform(_ action: ForgeAction, _ args: Arguments) async throws -> JSON {
        let project = try args.required("project")
        let root = "projects/" + (try args.pathID("project"))
        let iid = action.needsRequest ? try args.positive("iid") : 0
        let mr = "\(root)/merge_requests/\(iid)"
        switch action {
        case .close, .reopen:
            let result = try await object(mr, method: "PUT", body: ["state_event": action.rawValue])
            guard result["state"] as? String == (action == .close ? "closed" : "opened") else {
                throw KafkaTools.Problem("GitLab did not confirm the requested state.")
            }
            return Self.pick(result, ["iid", "state", "web_url"])
        case .reviewers:
            guard case .array(let values) = args.values["reviewers"], !values.isEmpty else { throw KafkaTools.Problem("Give reviewer IDs.") }
            let ids = try values.map { try Arguments(["id": $0]).positive("id") }
            let result = try await object(mr, method: "PUT", body: ["reviewer_ids": ids])
            return ["reviewers": (result["reviewers"] as? [JSON] ?? []).map { Self.pick($0, ["id", "username"]) }]
        case .changes, .comment:
            let sha = try args.commitSHA(gitLab: true)
            let current = try ForgeAction.object(await request("GET", mr, pinned: true))
            guard current["sha"] as? String == sha else { throw KafkaTools.Problem("Review the current merge request head again.") }
            if action == .changes {
                let path: String
                if Int(project) != nil {
                    let info = try ForgeAction.object(await request("GET", root, pinned: true))
                    guard let full = info["path_with_namespace"] as? String else { throw KafkaTools.Problem("Project path unavailable.") }
                    path = full
                } else { path = project }
                let query = "mutation($path:ID!,$iid:String!){mergeRequestRequestChanges(input:{projectPath:$path,iid:$iid}){errors mergeRequest{iid}}}"
                let data = try await request("POST", "graphql", body: ["query": query, "variables": ["path": path, "iid": String(iid)]])
                let reply = try ForgeAction.graphResult(data, "mergeRequestRequestChanges")
                guard (reply["mergeRequest"] as? JSON)?["iid"] as? String == String(iid) else { throw KafkaTools.Problem("Review not confirmed.") }
                return ["iid": iid, "changes_requested": true]
            }
            guard let refs = current["diff_refs"] as? JSON, refs["head_sha"] as? String == sha,
                  let base = refs["base_sha"] as? String, let start = refs["start_sha"] as? String else {
                throw KafkaTools.Problem("The diff is not ready for this revision.")
            }
            let path = try args.required("path")
            let position: JSON = ["position_type": "text", "base_sha": base, "start_sha": start, "head_sha": sha,
                                  "old_path": args.text("old_path") ?? path, "new_path": path, "new_line": try args.positive("line")]
            let reply = try await object(mr + "/discussions", method: "POST", body: ["body": try args.required("body"), "position": position])
            return Self.pick(reply, ["id", "individual_note"])
        case .discussions:
            let page = args.values["page"] == nil ? 1 : try args.positive("page")
            let rows = try await list(mr + "/discussions", ["page": String(page), "per_page": "30"])
            let threads: [JSON] = rows.compactMap { row in
                guard let id = row["id"], let notes = row["notes"] as? [JSON], let first = notes.first,
                      let position = first["position"] as? JSON else { return nil }
                return ["id": id, "path": position["new_path"] ?? position["old_path"] ?? "",
                        "line": position["new_line"] ?? position["old_line"] ?? NSNull(),
                        "isResolved": first["resolved"] ?? false, "comments": notes.prefix(10).map { Self.pick($0, ["body", "author"]) }]
            }
            return ["threads": threads, "page": page, "may_have_more": rows.count == 30]
        case .resolve:
            let path = mr + "/discussions/" + (try args.pathID("thread_id"))
            let result = try await object(path, method: "PUT", body: ["resolved": true])
            guard let notes = result["notes"] as? [JSON], notes.first?["resolved"] as? Bool == true else {
                throw KafkaTools.Problem("Discussion resolution not confirmed.")
            }
            return ["resolved": true, "iid": iid]
        case .checks:
            let current = try await object(mr)
            var status = Self.pick(current, ["sha", "state", "has_conflicts", "detailed_merge_status", "merge_when_pipeline_succeeds"])
            if let pipeline = current["head_pipeline"] as? JSON { status["pipeline"] = Self.pick(pipeline, ["id", "status", "web_url"]) }
            if let approval = try? await object(mr + "/approvals") {
                status["approvals"] = Self.pick(approval, ["approved", "approvals_required", "approvals_left"])
            }
            return status
        case .retryJob, .playJob, .start:
            var body: JSON = [:]
            let path: String
            if action == .start {
                path = root + "/pipeline"
                body["ref"] = try args.required("ref")
            } else {
                let id = try args.positive("job_id")
                path = "\(root)/jobs/\(id)/" + (action == .retryJob ? "retry" : "play")
            }
            if action != .retryJob {
                let variables = try args.parameters("variables")
                if !variables.isEmpty {
                    body[action == .start ? "variables" : "job_variables_attributes"] =
                        variables.sorted { $0.key < $1.key }.map { ["key": $0.key, "value": $0.value] }
                }
            }
            let result = try await object(path, method: "POST", body: body)
            guard let id = result["id"] as? Int, id > 0 else {
                throw KafkaTools.Problem("GitLab returned no ID. Check CI before retrying.")
            }
            return Self.pick(result, ["id", "name", "ref", "sha", "status", "web_url"])
        case .retry, .cancel:
            let id = try args.positive("pipeline_id")
            let path = "\(root)/pipelines/\(id)/" + (action == .retry ? "retry" : "cancel")
            return Self.pick(try await object(path, method: "POST"), ["id", "status", "web_url"])
        case .auto:
            let result = try await object(mr + "/merge", method: "PUT", body: ["sha": try args.commitSHA(gitLab: true), "auto_merge": true])
            guard result["iid"] as? Int == iid, result["state"] as? String == "merged" || result["merge_when_pipeline_succeeds"] as? Bool == true else {
                throw KafkaTools.Problem("GitLab did not confirm auto-merge. Check the merge request before retrying.")
            }
            return Self.pick(result, ["iid", "state", "merge_when_pipeline_succeeds", "web_url"])
        case .tag:
            let body: JSON = ["tag_name": try args.required("tag"), "ref": try args.commitSHA(gitLab: true)]
            return Self.pick(try await object(root + "/repository/tags", method: "POST", body: body), ["name", "target"])
        case .release:
            let body: JSON = ["tag_name": try args.required("tag"), "name": try args.required("title"), "description": try args.required("body")]
            return Self.pick(try await object(root + "/releases", method: "POST", body: body), ["tag_name", "name", "released_at"])
        }
    }
}
