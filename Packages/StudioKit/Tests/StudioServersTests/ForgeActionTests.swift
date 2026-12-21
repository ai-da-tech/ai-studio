import Foundation
import MCP
@testable import StudioServers
import Testing

@Test func forgeActionsCheckAccessBeforeDispatch() async throws {
    let host = "permissions.forge.test"
    let session = CIStub.session([host: [:]])
    let github = GitHubTools(apiURL: host, token: "t", allowsApprovals: true, session: session)
    let gitlab = GitLabTools(host: host, token: "t", allowsWrites: false, session: session)
    for action in ForgeAction.allCases where !action.readOnly {
        #expect(!github.tools.contains { $0.name == action.name(false) })
        #expect(!gitlab.tools.contains { $0.name == action.name(true) })
        #expect(await github.call(action.name(false), [:]).isError == true)
        #expect(await gitlab.call(action.name(true), [:]).isError == true)
    }
    #expect(CIStub.requests(to: host).isEmpty)
}

@Test func forgeWritesUseTheExpectedHostMethodAndRevision() async throws {
    let host = "actions.forge.test"
    let sha = String(repeating: "a", count: 40)
    let root = "projects/o%2Fr"
    let mr = root + "/merge_requests/3"
    let session = CIStub.session([host: [
        "POST repos/o/r/actions/runs/7/rerun-failed-jobs": CIReply(status: 201),
        "PATCH repos/o/r/pulls/3": CIReply(body: #"{"state":"closed"}"#),
        "POST repos/o/r/git/refs": CIReply(body: #"{"ref":"refs/tags/v1"}"#),
        "POST " + root + "/pipelines/7/cancel": CIReply(body: #"{"id":7}"#),
        "PUT " + mr + "/merge": CIReply(body: #"{"iid":3,"merge_when_pipeline_succeeds":true}"#),
        mr: CIReply(body: #"{"sha":"\#(sha)","diff_refs":{"head_sha":"\#(sha)","base_sha":"b","start_sha":"s"}}"#),
        "POST " + mr + "/discussions": CIReply(body: #"{"id":"discussion"}"#),
        "POST api/graphql": CIReply(body: #"{"data":{"mergeRequestRequestChanges":{"errors":[],"mergeRequest":{"iid":"3"}}}}"#),
    ]])
    let gh = GitHubTools(apiURL: host, token: "t", repository: "o/r", allowsWrites: true, session: session)
    let gl = GitLabTools(host: host, token: "t", allowsWrites: true, session: session)
    #expect(await gh.call("github_retry_failed_jobs", ["run_id": 7.5]).isError == true)
    #expect(CIStub.requests(to: host).isEmpty)
    #expect(await gh.call("github_retry_failed_jobs", ["run_id": 7]).isError != true)
    #expect(await gh.call("github_close_pull_request", ["pull_request": 3]).isError != true)
    #expect(await gh.call("github_create_tag", ["tag": "v1", "sha": .string(sha)]).isError != true)
    #expect(await gl.call("gitlab_cancel_pipeline", ["project": "o/r", "pipeline_id": 7]).isError != true)
    var args: [String: Value] = ["project": "o/r", "iid": 3, "sha": .string(sha)]
    #expect(await gl.call("gitlab_enable_auto_merge", args).isError != true)
    let payload = try ForgeAction.object(CIStub.lastBody(host))
    #expect(payload["sha"] as? String == sha && payload["auto_merge"] as? Bool == true)
    #expect(await gl.call("gitlab_request_changes", args).isError != true)
    args["path"] = "file.swift"
    args["line"] = 4
    args["body"] = "Review"
    #expect(await gl.call("gitlab_comment_on_line", args).isError != true)
    let position = try #require(try ForgeAction.object(CIStub.lastBody(host))["position"] as? [String: Any])
    #expect(position["new_line"] as? Int == 4 && position["head_sha"] as? String == sha)
}

@Test func githubAutoMergePinsHeadAndRejectsGraphErrors() async throws {
    let host = "graphql.forge.test"
    let sha = String(repeating: "a", count: 40)
    let reply = #"{"data":{"repository":{"pullRequest":{"id":"pr","headRefOid":"\#(sha)"}},"enablePullRequestAutoMerge":{"pullRequest":{"number":3,"merged":false,"autoMergeRequest":{"enabledAt":"now"}}}}}"#
    let session = CIStub.session([host: ["POST api/graphql": CIReply(body: reply)]])
    let gh = GitHubTools(apiURL: host, token: "t", repository: "o/r", allowsWrites: true, session: session)
    let result = await gh.call("github_enable_auto_merge", ["pull_request": 3, "sha": .string(sha)])
    #expect(result.isError != true, "\(ciText(result))")
    let data = try ForgeAction.object(CIStub.lastBody(host))
    #expect((data["variables"] as? [String: Any])?["sha"] as? String == sha)
    #expect((data["query"] as? String)?.contains("expectedHeadOid") == true)
    #expect(throws: (any Error).self) {
        try ForgeAction.graphResult(Data(#"{"errors":[{"message":"denied"}],"data":{"repository":{}}}"#.utf8), "repository")
    }
}
