import Foundation
import MCP

extension GitHubTools {
    func perform(_ action: ForgeAction, _ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        guard let account = credentials.current() else { throw KafkaTools.Problem("Sign in to GitHub first.") }
        let root = "repos/\(repo)"
        let number = action.needsRequest ? try args.positive("pull_request") : 0
        let pull = "\(root)/pulls/\(number)"
        func write(_ path: String, _ body: JSON, method: String = "POST") async throws -> JSON {
            let payload = try JSONSerialization.data(withJSONObject: body)
            let (data, _) = try await send(path, account: account, payload: payload, method: method)
            return try ForgeAction.object(data)
        }
        func graph(_ query: String, _ variables: JSON, _ key: String) async throws -> JSON {
            let payload = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
            let (data, _) = try await send("graphql", account: account, payload: payload)
            return try ForgeAction.graphResult(data, key)
        }
        switch action {
        case .close, .reopen:
            let state = action == .close ? "closed" : "open"
            let result = try await write(pull, ["state": state], method: "PATCH")
            guard result["state"] as? String == state else { throw KafkaTools.Problem("GitHub did not confirm the requested state.") }
            return Self.picked(result, ["number", "state", "html_url"])
        case .reviewers:
            guard case .array(let values) = args.values["reviewers"], !values.isEmpty else { throw KafkaTools.Problem("Give reviewer logins.") }
            let names = try values.map { try Arguments(["login": $0]).required("login") }
            let result = try await write(pull + "/requested_reviewers", ["reviewers": names])
            return ["requested_reviewers": (result["requested_reviewers"] as? [JSON] ?? []).compactMap { $0["login"] as? String }]
        case .comment, .changes:
            let (_, _, sha) = try reviewedPullRequest(args)
            let body = try args.required("body")
            let (data, _) = try await send(pull, account: account)
            guard (try ForgeAction.object(data)["head"] as? JSON)?["sha"] as? String == sha else {
                throw KafkaTools.Problem("The pull request head changed. Review it again.")
            }
            if action == .changes {
                let reply = try await write(pull + "/reviews", ["commit_id": sha, "event": "REQUEST_CHANGES", "body": body])
                guard reply["state"] as? String == "CHANGES_REQUESTED" else { throw KafkaTools.Problem("Review not confirmed.") }
                return Self.picked(reply, ["id", "state", "html_url", "commit_id"])
            }
            let reply = try await write(pull + "/comments", ["commit_id": sha, "path": try args.required("path"),
                                                              "line": try args.positive("line"), "side": "RIGHT", "body": body])
            return Self.picked(reply, ["id", "html_url", "path", "line"])
        case .playJob:
            throw KafkaTools.Problem("GitHub does not support starting an individual manual job.")
        case .retryJob:
            let id = try args.positive("job_id")
            let (_, response) = try await send("\(root)/actions/jobs/\(id)/rerun", account: account, payload: Data("{}".utf8))
            return ["job_id": id, "accepted": true, "status": response.statusCode]
        case .start:
            let workflow = try args.pathID("workflow_id")
            let ref = try args.required("ref")
            var body: JSON = ["ref": ref]
            let inputs = try args.parameters("inputs")
            if !inputs.isEmpty { body["inputs"] = inputs }
            let payload = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await send("\(root)/actions/workflows/\(workflow)/dispatches", account: account, payload: payload)
            var result: JSON = ["ref": ref, "accepted": true, "status": response.statusCode]
            if let reply = try? ForgeAction.object(data) {
                for key in ["workflow_run_id", "run_url", "html_url"] { result[key] = reply[key] }
            }
            return result
        case .retry, .cancel:
            let id = try args.positive("run_id")
            let operation = action == .retry ? "rerun-failed-jobs" : "cancel"
            let (_, response) = try await send("\(root)/actions/runs/\(id)/\(operation)", account: account, payload: Data("{}".utf8))
            return ["run_id": id, "accepted": true, "status": response.statusCode]
        case .tag:
            let tag = try args.required("tag")
            let reply = try await write(root + "/git/refs", ["ref": "refs/tags/" + tag, "sha": try args.commitSHA(gitLab: false)])
            return Self.picked(reply, ["ref", "object"])
        case .release:
            let tag = try args.pathID("tag")
            let body: JSON = ["tag_name": try args.required("tag"), "name": try args.required("title"), "body": try args.required("body")]
            _ = try await send(root + "/git/ref/tags/" + tag, account: account)
            return Self.picked(try await write(root + "/releases", body), ["id", "tag_name", "html_url", "published_at"])
        case .checks, .discussions, .auto, .resolve:
            let parts = repo.components(separatedBy: "/")
            var vars: JSON = ["owner": parts[0].removingPercentEncoding ?? parts[0], "repo": parts[1].removingPercentEncoding ?? parts[1], "n": number]
            if action == .resolve {
                let id = try args.required("thread_id")
                let node = try await graph("query($id:ID!){node(id:$id){... on PullRequestReviewThread{pullRequest{number repository{nameWithOwner}}}}}", ["id": id], "node")
                guard let pr = node["pullRequest"] as? JSON, pr["number"] as? Int == number,
                      let owner = (pr["repository"] as? JSON)?["nameWithOwner"] as? String,
                      owner.lowercased() == repo.lowercased() else { throw KafkaTools.Problem("Thread does not belong to this pull request.") }
                let result = try await graph("mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}", ["id": id], "resolveReviewThread")
                guard let thread = result["thread"] as? JSON, thread["isResolved"] as? Bool == true else { throw KafkaTools.Problem("Resolution not confirmed.") }
                return thread
            }
            let threads = action == .discussions
            let fields = threads
                ? "reviewThreads(first:30,after:$after){pageInfo{hasNextPage endCursor} nodes{id path line isResolved comments(first:10){nodes{body author{login} url} pageInfo{hasNextPage}}}}"
                : "id headRefOid state merged mergeable mergeStateStatus reviewDecision autoMergeRequest{enabledAt} commits(last:1){nodes{commit{statusCheckRollup{state}}}}"
            if threads { vars["after"] = args.text("after") }
            let query = "query($owner:String!,$repo:String!,$n:Int!\(threads ? ",$after:String" : "")){repository(owner:$owner,name:$repo){pullRequest(number:$n){\(fields)}}}"
            let result = try await graph(query, vars, "repository")
            guard let pr = result["pullRequest"] as? JSON else { throw KafkaTools.Problem("Pull request unavailable.") }
            guard action == .auto else { return pr }
            let sha = try args.commitSHA(gitLab: false)
            guard let id = pr["id"] as? String, pr["headRefOid"] as? String == sha else { throw KafkaTools.Problem("Review the current head again.") }
            let reply = try await graph("mutation($id:ID!,$sha:GitObjectID!){enablePullRequestAutoMerge(input:{pullRequestId:$id,expectedHeadOid:$sha}){pullRequest{number merged autoMergeRequest{enabledAt}}}}", ["id": id, "sha": sha], "enablePullRequestAutoMerge")
            guard let updated = reply["pullRequest"] as? JSON,
                  updated["merged"] as? Bool == true || updated["autoMergeRequest"] is JSON else { throw KafkaTools.Problem("Auto-merge not confirmed.") }
            return updated
        }
    }
}
