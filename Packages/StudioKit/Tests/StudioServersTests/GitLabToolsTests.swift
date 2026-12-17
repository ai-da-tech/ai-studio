import Foundation
import MCP
@testable import StudioServers
import Testing

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

@Test func gitLabPathsAndLogsAreAsTheAPIWantsThem() {
    #expect(GitLabTools.segment("group/sub/name") == "group%2Fsub%2Fname")
    #expect(GitLabTools.segment("src/a b+c.go") == "src%2Fa%20b%2Bc.go")
    #expect(GitLabTools.plain("section_start:1700000000:build_script[collapsed=true]\r\u{1B}[0K\u{1B}[32;1m$ make\u{1B}[0;m\r\nok\n") == "$ make\nok\n")
    // A failed job's tail is the script's end and GitLab's verdict, not the runner's cleaning up.
    #expect(GitLabTools.withoutHousekeeping("$ make\nmake: *** [all] Error 2\nUploading artifacts...\nartifacts: found 2\nCleaning up project directory and file based variables\nERROR: Job failed: exit code 1")
            == "$ make\nmake: *** [all] Error 2\nERROR: Job failed: exit code 1")
    #expect(GitLabTools.withoutHousekeeping("$ make\nok") == "$ make\nok")
    // A runner that writes timestamps puts the time and the stream before each line.
    #expect(GitLabTools.plain("2026-12-16T12:06:58.871603Z 00O+Cleaning up\n2026-12-16T12:06:59.372646Z 01O\n2026-12-16T12:06:59.410353Z 00E ERROR: Job failed\n")
            == "Cleaning up\n\nERROR: Job failed\n")
    #expect(GitLabTools(host: "https://git.example.com/", token: "t", allowsWrites: false).base.absoluteString == "https://git.example.com/api/v4/")
    #expect(GitLabTools(host: "gitlab.com", token: "t", allowsWrites: false).base.absoluteString == "https://gitlab.com/api/v4/")
    #expect(!GitLabTools(host: "", token: "t", allowsWrites: false).tools.contains { $0.name == "gitlab_comment" })
    #expect(GitLabTools(host: "", token: "t", allowsWrites: true).tools.contains { $0.name == "gitlab_comment" })
}

/// `STUDIO_GITLAB_LIVE` is `host project`, a public project read without a token, such as `gitlab.com gitlab-org/gitlab-runner`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_GITLAB_LIVE"] != nil))
func gitLabToolsReadAPublicProject() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_GITLAB_LIVE"]!.split(separator: " ").map(String.init)
    let tools = GitLabTools(host: parts[0], token: "", allowsWrites: false)
    let project = Value.string(parts[1])
    let issues = text(await tools.call("gitlab_list_issues", ["project": project, "limit": 2]))
    #expect(issues.contains("\"iid\""), "\(issues.prefix(300))")
    let requests = await tools.call("gitlab_list_merge_requests", ["project": project, "state": "merged", "limit": 1])
    let iid = try #require((try JSONSerialization.jsonObject(with: Data(text(requests).utf8)) as? [[String: Any]])?.first?["iid"] as? Int, "\(text(requests).prefix(300))")
    let request = text(await tools.call("gitlab_get_merge_request", ["project": project, "iid": .int(iid)]))
    #expect(request.contains("\"source_branch\"") && request.contains("\"comments\""), "\(request.prefix(300))")
    let diff = text(await tools.call("gitlab_merge_request_diff", ["project": project, "iid": .int(iid)]))
    #expect(diff.hasPrefix("diff --git a/") || diff == "No changes.", "\(diff.prefix(300))")
    let file = text(await tools.call("gitlab_read_file", ["project": project, "path": "README.md"]))
    #expect(file.count > 100, "\(file.prefix(300))")
    let pipelines = await tools.call("gitlab_list_pipelines", ["project": project, "limit": 3])
    #expect(pipelines.isError != true, "\(text(pipelines).prefix(300))")
    let missing = await tools.call("gitlab_get_issue", ["project": project, "iid": 999_999_999])
    #expect(missing.isError == true && text(missing).contains("has no"))
}
