import Foundation
import MCP
@testable import StudioServers
import Testing

/// A stand-in for GitLab's REST API: answers by path and query from the routes set for the host the tools were
/// pointed at (one host per test, so the tests run side by side), and keeps what was asked.
private final class GitLabStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: [String: String]] = [:]
    nonisolated(unsafe) static var asked: [String: [String]] = [:]
    nonisolated(unsafe) private static var bodies: [String: Data] = [:]
    private static let lock = NSLock()

    static func serve(host: String, allowsWrites: Bool = false, _ routes: [String: String]) -> GitLabTools {
        lock.withLock {
            Self.routes[host] = routes
            asked[host] = []
            bodies[host] = nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitLabStub.self]
        return GitLabTools(host: host, token: "t", allowsWrites: allowsWrites, session: URLSession(configuration: configuration))
    }

    static func requests(to host: String) -> [String] { lock.withLock { asked[host] ?? [] } }
    static func lastBody(_ host: String) -> Data { lock.withLock { bodies[host] ?? Data() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = (components?.percentEncodedPath ?? "").replacingOccurrences(of: "/api/v4/", with: "")
        let query = (components?.queryItems ?? []).sorted { $0.name < $1.name }.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        let method = request.httpMethod ?? "GET"
        let prefix = method == "GET" ? "" : method + " "
        let key = prefix + (query.isEmpty ? path : path + "?" + query)
        let host = url.host() ?? ""
        let payload = request.capturedBody()
        let body = Self.lock.withLock { () -> String? in
            Self.bodies[host] = payload
            Self.asked[host, default: []].append(key)
            return Self.routes[host]?[key]
        }
        let status = switch body {
        case nil: 404
        case "conflict": 409
        case "unauthorized": 401
        default: key.hasPrefix("POST ") && path.hasSuffix("/merge_requests") ? 201 : 200
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((body ?? #"{"message":"404 Not Found"}"#).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

private func json(_ result: CallTool.Result) throws -> Any {
    #expect(result.isError != true, "\(text(result).prefix(300))")
    return try JSONSerialization.jsonObject(with: Data(text(result).utf8))
}

private let sha1 = "1111111111111111111111111111111111111111"
private let sha2 = "2222222222222222222222222222222222222222"
private let sha3 = "3333333333333333333333333333333333333333"

private func pipeline(_ id: Int, _ status: String, ref: String = "main", sha: String = sha1) -> String {
    #"{"id":\#(id),"status":"\#(status)","ref":"\#(ref)","sha":"\#(sha)","source":"push","created_at":"2026-12-16T10:00:00Z","updated_at":"2026-12-16T10:05:00Z","web_url":"https://ci.test/p/\#(id)"}"#
}

private let testJob = #"{"id":9001,"name":"unit tests","stage":"test","status":"failed","failure_reason":"script_failure","allow_failure":false,"duration":61.5,"finished_at":"2026-12-16T10:05:00Z","web_url":"https://ci.test/j/9001","ref":"main","pipeline":{"id":103}}"#
private let lintJob = #"{"id":9002,"name":"lint","stage":"test","status":"failed","failure_reason":"script_failure","allow_failure":true,"duration":3,"web_url":"https://ci.test/j/9002"}"#
private let buildJob = #"{"id":9000,"name":"build","stage":"build","status":"success","failure_reason":null,"allow_failure":false,"duration":20}"#

private let trace = "section_start:1:step\r\u{1B}[0K\u{1B}[32;1m$ swift test\u{1B}[0;m\n" + (1...50).map { "line \($0)" }.joined(separator: "\n")
    + "\n\u{1B}[31;1mFAIL: TestCheckout\u{1B}[0;m\n\nERROR: Job failed: exit code 1\n"

@Test func gitLabCIToolsAreReadOnlyAndRegistered() {
    let tools = GitLabTools(host: "", token: "t", allowsWrites: false).tools
    for name in ["gitlab_pipeline_status", "gitlab_failing_pipelines", "gitlab_list_jobs", "gitlab_list_releases", "gitlab_get_release", "gitlab_list_tags", "gitlab_list_deployments"] {
        let tool = tools.first { $0.name == name }
        #expect(tool?.annotations.readOnlyHint == true, "\(name)")
    }
    // The same with writes on: the new ones read only, so the permission gate never asks for them.
    let writable = GitLabTools(host: "", token: "t", allowsWrites: true).tools
    #expect(writable.filter { $0.annotations.readOnlyHint != true }.map(\.name).sorted() == (["gitlab_approve_merge_request", "gitlab_comment", "gitlab_create_issue", "gitlab_create_merge_request", "gitlab_merge_merge_request"] + ForgeAction.allCases.filter { !$0.readOnly }.map { $0.name(true) }).sorted())
    #expect(Set(writable.map(\.name)).count == writable.count)
}

@Test func gitLabCreatesMergeRequestsOnlyWithWriteAccess() async throws {
    let name = "gitlab_create_merge_request"
    let host = "mr-create.test"
    let route = "POST projects/group%2Fsub%2Frepo/merge_requests"
    let tools = GitLabStub.serve(host: host, allowsWrites: true, [
        route: #"{"iid":17,"web_url":"https://mr-create.test/group/sub/repo/-/merge_requests/17","state":"opened"}"#,
        "POST projects/7/merge_requests": "conflict",
        "POST projects/8/merge_requests": "unauthorized",
        "POST projects/9/merge_requests": "{}",
    ])
    let args: [String: Value] = ["project": "group/sub/repo", "source_branch": "feat/a+b", "target_branch": "main",
                                 "title": "Draft: Changes", "description": "First\n\n  * second", "labels": "ui,review"]
    let read = GitLabStub.serve(host: "mr-read.test", [:])
    #expect(!read.tools.contains { $0.name == name })
    #expect(await read.call(name, args).isError == true)
    #expect(GitLabStub.requests(to: "mr-read.test").isEmpty)
    for key in ["project", "title", "source_branch", "target_branch"] {
        var invalid = args
        invalid[key] = "  "
        #expect(await tools.call(name, invalid).isError == true)
    }
    var same = args
    same["source_branch"] = "main"
    #expect(await tools.call(name, same).isError == true)
    #expect(GitLabStub.requests(to: host).isEmpty)
    let result = try #require(try json(await tools.call(name, args)) as? [String: Any])
    #expect(result["iid"] as? Int == 17)
    #expect(result["web_url"] as? String == "https://mr-create.test/group/sub/repo/-/merge_requests/17")
    let payload = try JSONDecoder().decode([String: String].self, from: GitLabStub.lastBody(host))
    #expect(payload == args.filter { $0.key != "project" }.compactMapValues(\.stringValue))
    for project in ["7", "8", "9"] {
        var input = args
        input["project"] = .string(project)
        let reply = await tools.call(name, input)
        #expect(reply.isError == true)
        if project == "7" { #expect(text(reply).contains("409")) }
        if project == "8" { #expect(text(reply).contains("401")) }
    }
    #expect(GitLabStub.requests(to: host) == [route] + ["7", "8", "9"].map { "POST projects/\($0)/merge_requests" })
}

@Test func gitLabFailingPipelinesShowWhyTheLatestOnesFailed() async throws {
    let tools = GitLabStub.serve(host: "failing.test", [
        "projects/g%2Fapp": #"{"default_branch":"main"}"#,
        "projects/g%2Fapp/pipelines?per_page=30&ref=main": "[\(pipeline(103, "failed", sha: sha3)),\(pipeline(102, "success", sha: sha2)),\(pipeline(101, "failed"))]",
        "projects/g%2Fapp/pipelines/103/jobs?per_page=100&scope[]=failed": "[\(testJob),\(lintJob)]",
        "projects/g%2Fapp/jobs/9001/trace": trace,
    ])
    let answer = try #require(try json(await tools.call("gitlab_failing_pipelines", ["project": "g/app", "lines": 5])) as? [String: Any])
    #expect(answer["ref"] as? String == "main")
    #expect((answer["latest"] as? [String: Any])?["status"] as? String == "failed")
    let failed = try #require(answer["failed"] as? [[String: Any]])
    #expect(failed.map { $0["id"] as? Int } == [103, 101])
    #expect(failed[0]["sha"] as? String == "33333333")
    // 103 stands: its failed jobs, why, and the end of the log of the one that counts, colours gone.
    let jobs = try #require(failed[0]["failed_jobs"] as? [[String: Any]])
    #expect(jobs.map { $0["name"] as? String } == ["unit tests", "lint"])
    #expect(jobs[0]["failure_reason"] as? String == "script_failure")
    let tail = try #require(jobs[0]["log_tail"] as? String)
    #expect(tail.contains("FAIL: TestCheckout") && tail.contains("ERROR: Job failed: exit code 1") && !tail.contains("\u{1B}"))
    #expect(tail.contains("earlier lines") && tail.split(separator: "\n").count == 6)
    // A job allowed to fail is listed without its log; 101 was passed by 102 and costs no more calls.
    #expect(jobs[1]["allow_failure"] as? Bool == true && jobs[1]["log_tail"] == nil)
    #expect(failed[1]["superseded_by_success"] as? Bool == true && failed[1]["failed_jobs"] == nil)
    let asked = GitLabStub.requests(to: "failing.test")
    #expect(!asked.contains { $0.contains("9002") || $0.contains("/pipelines/101") })
}

@Test func gitLabFailingPipelinesSayWhenNothingFailed() async throws {
    let tools = GitLabStub.serve(host: "green.test", [
        "projects/g%2Fapp/pipelines?per_page=30&ref=release/1": "[\(pipeline(5, "success", ref: "release/1"))]",
    ])
    let answer = try #require(try json(await tools.call("gitlab_failing_pipelines", ["project": "g/app", "ref": "release/1"])) as? [String: Any])
    #expect((answer["failed"] as? [Any])?.isEmpty == true)
    #expect((answer["note"] as? String)?.contains("None of the newest 1") == true)
    let none = GitLabStub.serve(host: "empty.test", ["projects/g%2Fapp/pipelines?per_page=30&ref=dev": "[]"])
    let empty = try #require(try json(await none.call("gitlab_failing_pipelines", ["project": "g/app", "ref": "dev"])) as? [String: Any])
    #expect((empty["note"] as? String)?.contains("No pipelines") == true)
}

@Test func gitLabPipelineStatusCountsJobsAndNamesTheFailed() async throws {
    let full = #"{"id":103,"status":"failed","ref":"main","sha":"\#(sha3)","source":"push","duration":90,"created_at":"2026-12-16T10:00:00Z","finished_at":"2026-12-16T10:05:00Z","web_url":"https://ci.test/p/103","user":{"username":"ann"},"yaml_errors":null}"#
    let tools = GitLabStub.serve(host: "status.test", [
        "projects/g%2Fapp": #"{"default_branch":"main"}"#,
        "projects/g%2Fapp/pipelines?per_page=1&ref=main": "[\(pipeline(103, "failed", sha: sha3))]",
        "projects/g%2Fapp/pipelines?per_page=1&sha=\(sha3)": "[\(pipeline(103, "failed", sha: sha3))]",
        "projects/g%2Fapp/pipelines/103": full,
        "projects/g%2Fapp/pipelines/103/jobs?page=1&per_page=100": "[\(buildJob),\(testJob),\(lintJob)]",
        "projects/g%2Fapp/pipelines/103/bridges?per_page=100": "[]",
        "projects/g%2Fapp/merge_requests/7": #"{"iid":7,"head_pipeline":{"id":103,"status":"failed"}}"#,
        "projects/g%2Fapp/merge_requests/8": #"{"iid":8,"head_pipeline":null,"pipeline":null}"#,
    ])
    for arguments in [["project": "g/app"], ["project": "g/app", "sha": .string(sha3)], ["project": "g/app", "merge_request": 7]] as [[String: Value]] {
        let answer = try #require(try json(await tools.call("gitlab_pipeline_status", arguments)) as? [String: Any])
        #expect(answer["id"] as? Int == 103 && answer["status"] as? String == "failed" && answer["sha"] as? String == "33333333")
        #expect(answer["jobs"] as? [String: Int] == ["success": 1, "failed": 2])
        #expect((answer["failed_jobs"] as? [[String: Any]])?.first?["failure_reason"] as? String == "script_failure")
        #expect(answer["yaml_errors"] == nil && answer["user"] == nil)
    }
    let none = try #require(try json(await tools.call("gitlab_pipeline_status", ["project": "g/app", "merge_request": 8])) as? [String: Any])
    #expect((none["pipeline"] as? String)?.contains("no pipeline") == true)
}

@Test func gitLabReleasesShowTheBuildOfTheirTag() async throws {
    let release = #"{"tag_name":"v1.2.0","name":"One two","description":"Notes","released_at":"2026-12-15T09:00:00Z","upcoming_release":false,"author":{"username":"ann"},"commit":{"id":"\#(sha2)","short_id":"22222222"},"assets":{"count":3,"links":[{"name":"app.dmg","url":"https://x/app.dmg","link_type":"package"}],"sources":[]},"milestones":[{"title":"M1"}],"_links":{"self":"https://ci.test/r/v1.2.0"}}"#
    let older = #"{"tag_name":"v1.1.0","name":"One one","released_at":"2026-11-01T09:00:00Z","upcoming_release":false,"author":{"username":"ann"},"commit":{"id":"\#(sha1)"},"assets":{"count":1,"links":[]}}"#
    let tools = GitLabStub.serve(host: "releases.test", [
        "projects/g%2Fapp/releases?per_page=10": "[\(release),\(older)]",
        "projects/g%2Fapp/releases/v1.2.0": release,
        "projects/g%2Fapp/pipelines?per_page=1&ref=v1.2.0&scope=tags": "[\(pipeline(200, "failed", ref: "v1.2.0", sha: sha2))]",
        "projects/g%2Fapp/pipelines?per_page=1&ref=v1.1.0&scope=tags": "[]",
        "projects/g%2Fapp/pipelines/200": #"{"id":200,"status":"failed","ref":"v1.2.0","sha":"\#(sha2)","web_url":"https://ci.test/p/200"}"#,
        "projects/g%2Fapp/pipelines/200/bridges?per_page=100": "[]",
        "projects/g%2Fapp/pipelines/200/jobs?page=1&per_page=100": #"[{"id":1,"name":"sign","stage":"release","status":"failed","failure_reason":"runner_system_failure","allow_failure":false},{"id":2,"name":"build","stage":"build","status":"success"}]"#,
    ])
    let list = try #require(try json(await tools.call("gitlab_list_releases", ["project": "g/app"])) as? [[String: Any]])
    #expect(list.map { $0["tag_name"] as? String } == ["v1.2.0", "v1.1.0"])
    #expect(list[0]["author"] as? String == "ann" && list[0]["commit"] as? String == "22222222" && list[0]["assets"] as? Int == 3)
    #expect((list[0]["pipeline"] as? [String: Any])?["status"] as? String == "failed")
    #expect(list[1]["pipeline"] == nil && list[1]["commit"] as? String == "11111111" && list[1]["upcoming"] == nil)

    let one = try #require(try json(await tools.call("gitlab_get_release", ["project": "g/app", "tag_name": "v1.2.0"])) as? [String: Any])
    #expect(one["description"] as? String == "Notes" && one["milestones"] as? [String] == ["M1"])
    #expect((one["asset_links"] as? [[String: Any]])?.first?["name"] as? String == "app.dmg")
    let built = try #require(one["pipeline"] as? [String: Any])
    #expect(built["status"] as? String == "failed" && built["jobs"] as? [String: Int] == ["failed": 1, "success": 1])
    #expect((built["failed_jobs"] as? [[String: Any]])?.first?["failure_reason"] as? String == "runner_system_failure")

    // Without pipelines the list is one call.
    let bare = GitLabStub.serve(host: "bare.test", ["projects/g%2Fapp/releases?per_page=10": "[\(older)]"])
    _ = try json(await bare.call("gitlab_list_releases", ["project": "g/app", "pipelines": false]))
    #expect(GitLabStub.requests(to: "bare.test") == ["projects/g%2Fapp/releases?per_page=10"])
}

@Test func gitLabJobsTagsAndDeploymentsAreShort() async throws {
    let tools = GitLabStub.serve(host: "lists.test", [
        "projects/g%2Fapp/pipelines/103/jobs?per_page=20&scope[]=failed": "[\(testJob)]",
        "projects/g%2Fapp/pipelines/103/jobs?per_page=100&scope[]=failed": "[\(testJob)]",
        "projects/g%2Fapp/pipelines/103": #"{"id":103,"status":"failed"}"#,
        "projects/g%2Fapp/pipelines/103/jobs?per_page=100": "[\(testJob)]",
        "projects/g%2Fapp/jobs?per_page=2": "[\(buildJob)]",
        "projects/g%2Fapp/repository/tags?order_by=updated&per_page=20&search=^v&sort=desc":
            #"[{"name":"v2","message":"","commit":{"id":"\#(sha2)","short_id":"22222222","title":"Release","created_at":"2026-12-15T09:00:00Z"},"release":{"tag_name":"v2"}},{"name":"v1","commit":{"id":"\#(sha1)"},"release":null}]"#,
        "projects/g%2Fapp/deployments?environment=production&order_by=created_at&per_page=20&sort=desc&status=failed":
            #"[{"id":5,"iid":3,"ref":"main","sha":"\#(sha3)","status":"failed","created_at":"2026-12-16T10:00:00Z","updated_at":"2026-12-16T10:03:00Z","user":{"username":"ann"},"environment":{"name":"production","id":1},"deployable":{"id":9100,"name":"deploy","status":"failed","web_url":"https://ci.test/j/9100","pipeline":{"id":103,"status":"failed","web_url":"https://ci.test/p/103"}}}]"#,
    ])
    let failed = try #require(try json(await tools.call("gitlab_list_jobs", ["project": "g/app", "pipeline_id": 103, "status": "failed"])) as? [[String: Any]])
    #expect(failed.count == 1 && failed[0]["failure_reason"] as? String == "script_failure" && failed[0]["pipeline_id"] as? Int == 103)
    #expect(failed[0]["allow_failure"] == nil)
    let project = try #require(try json(await tools.call("gitlab_list_jobs", ["project": "g/app", "limit": 2])) as? [[String: Any]])
    #expect(project.first?["name"] as? String == "build" && project.first?["failure_reason"] == nil)

    let tags = try #require(try json(await tools.call("gitlab_list_tags", ["project": "g/app", "search": "^v"])) as? [[String: Any]])
    #expect(tags.map { $0["name"] as? String } == ["v2", "v1"] && tags.map { $0["released"] as? Bool } == [true, false])
    #expect(tags[0]["commit"] as? String == "22222222" && tags[1]["commit"] as? String == "11111111")

    let deployments = try #require(try json(await tools.call("gitlab_list_deployments", ["project": "g/app", "environment": "production", "status": "failed"])) as? [[String: Any]])
    #expect(deployments.first?["environment"] as? String == "production" && deployments.first?["sha"] as? String == "33333333")
    #expect((deployments.first?["job"] as? [String: Any])?["id"] as? Int == 9100)
    #expect((deployments.first?["pipeline"] as? [String: Any])?["id"] as? Int == 103)

    // The pipeline tool can be asked for its failed jobs alone.
    let only = try #require(try json(await tools.call("gitlab_get_pipeline", ["project": "g/app", "pipeline_id": 103, "only_failed": true])) as? [String: Any])
    #expect((only["jobs"] as? [[String: Any]])?.map { $0["name"] as? String } == ["unit tests"])
}

@Test func gitLabCIToolsExplainWhatGitLabRefuses() async throws {
    let tools = GitLabStub.serve(host: "refused.test", [:])
    let missing = await tools.call("gitlab_get_release", ["project": "g/app", "tag_name": "v9"])
    #expect(missing.isError == true && text(missing).contains("has no"))
    let noProject = await tools.call("gitlab_list_releases", [:])
    #expect(noProject.isError == true && text(noProject) == "Give project.")
}

@Test func gitLabFindsAPipelineByAShortSHAAndAChildsFailure() async throws {
    let tools = GitLabStub.serve(host: "child.test", [
        "projects/g%2Fapp/repository/commits/33333333": #"{"id":"\#(sha3)","short_id":"33333333"}"#,
        "projects/g%2Fapp/pipelines?per_page=1&sha=\(sha3)": "[\(pipeline(300, "failed", sha: sha3))]",
        "projects/g%2Fapp/pipelines/300": #"{"id":300,"status":"failed","ref":"main","sha":"\#(sha3)"}"#,
        "projects/g%2Fapp/pipelines/300/jobs?page=1&per_page=100": "[\(buildJob)]",
        // Its trigger job failed with the child pipeline, in another project.
        "projects/g%2Fapp/pipelines/300/bridges?per_page=100": #"[{"id":77,"name":"deploy","status":"failed","downstream_pipeline":{"id":400,"project_id":42,"status":"failed","ref":"main","sha":"\#(sha3)"}}]"#,
        "projects/42/pipelines/400": #"{"id":400,"status":"failed","ref":"main","sha":"\#(sha3)"}"#,
        "projects/42/pipelines/400/jobs?page=1&per_page=100": "[\(testJob)]",
    ])
    let answer = try #require(try json(await tools.call("gitlab_pipeline_status", ["project": "g/app", "sha": "33333333"])) as? [String: Any])
    #expect(answer["id"] as? Int == 300)
    #expect(answer["failed_jobs"] == nil)
    let children = try #require(answer["failed_downstream"] as? [[String: Any]])
    #expect(children.first?["id"] as? Int == 400)
    #expect((children.first?["failed_jobs"] as? [[String: Any]])?.first?["name"] as? String == "unit tests")
}

@Test func gitLabQueriesEscapeWhatGitLabWouldReadOtherwise() {
    #expect(GitLabTools.query(["ref": "v1.2.3+45", "per_page": "1"]) == "per_page=1&ref=v1.2.3%2B45")
    #expect(GitLabTools.query(["scope[]": "failed"]) == "scope%5B%5D=failed")
    #expect(GitLabTools.query(["ref": "feature/a b"]) == "ref=feature%2Fa%20b")
}

@Test func gitLabLogTailsKeepWhatAProgressBarLastShowed() {
    let log = "Downloading 10%\rDownloading 50%\rDownloading 100%\nDone\n"
    #expect(GitLabTools.tail(log, lines: 5) == "Downloading 100%\nDone")
}

@Test func gitLabMergeRequiresTheReviewedHeadAndConfirmedMerge() async throws {
    let name = "gitlab_merge_merge_request"
    let host = "merge.test"
    let path = "PUT projects/group%2Frepo/merge_requests/42/merge?sha="
    let tools = GitLabStub.serve(host: host, allowsWrites: true, [
        path + sha1: #"{"iid":42,"state":"merged","merge_commit_sha":"abc"}"#,
        path + sha2: "conflict",
        path + sha3: #"{"iid":42,"state":"opened"}"#,
    ])
    #expect(tools.tools.first { $0.name == name }?.annotations.destructiveHint == true)
    var args: [String: Value] = ["project": "group/repo", "iid": 42]
    #expect(await tools.call(name, args).isError == true)
    args["sha"] = .string(sha1)
    let read = GitLabStub.serve(host: "merge-read.test", [:])
    #expect(!read.tools.contains { $0.name == name })
    #expect(await read.call(name, args).isError == true)
    #expect(GitLabStub.requests(to: "merge-read.test").isEmpty)
    let result = try #require(try json(await tools.call(name, args)) as? [String: Any])
    #expect(result["merge_commit_sha"] as? String == "abc")
    args["sha"] = .string(sha2)
    let stale = await tools.call(name, args)
    #expect(stale.isError == true && text(stale).contains("409"))
    args["sha"] = .string(sha3)
    #expect(await tools.call(name, args).isError == true)
    #expect(GitLabStub.requests(to: host) == [sha1, sha2, sha3].map { path + $0 })
}

@Test func gitLabApprovalUsesTheReviewedRevision() async throws {
    let host = "review.test"
    let path = "projects/group%2Frepo/merge_requests/42"
    let name = "gitlab_approve_merge_request"
    let tools = GitLabStub.serve(host: host, allowsWrites: true, [
        path: #"{"iid":42,"sha":"\#(sha1)"}"#,
        "POST " + path + "/approve?sha=" + sha1: #"{"iid":42,"approved":false,"approvals_required":2,"approvals_left":1}"#,
        "POST " + path + "/approve?sha=" + sha2: "conflict",
        "POST " + path + "/approve?sha=" + sha3: "{}",
    ])
    var arguments: [String: Value] = ["project": "group/repo", "iid": 42]
    let mr = try #require(try json(await tools.call("gitlab_get_merge_request", arguments)) as? [String: Any])
    #expect(mr["sha"] as? String == sha1)
    let before = GitLabStub.requests(to: host)
    #expect(await tools.call(name, arguments).isError == true)
    arguments["sha"] = "abc"
    #expect(await tools.call(name, arguments).isError == true)
    #expect(GitLabStub.requests(to: host) == before)
    arguments["sha"] = .string(sha1)
    let result = try #require(try json(await tools.call(name, arguments)) as? [String: Any])
    #expect(result["approval_recorded"] as? Bool == true)
    #expect(result["approved"] as? Bool == false)
    #expect(result["approvals_left"] as? Int == 1)
    arguments["sha"] = .string(sha2)
    let stale = await tools.call(name, arguments)
    #expect(stale.isError == true && text(stale).contains("409"))
    arguments["sha"] = .string(sha3)
    #expect(await tools.call(name, arguments).isError == true)
    #expect(GitLabStub.requests(to: host) == before + [sha1, sha2, sha3].map { "POST " + path + "/approve?sha=" + $0 })
    let read = GitLabStub.serve(host: "readonly.test", [:])
    #expect(!read.tools.contains { $0.name == name })
    #expect(await read.call(name, arguments).isError == true)
    #expect(GitLabStub.requests(to: "readonly.test").isEmpty)
}

@Test func gitLabCommunityApprovalCanOmitTheMergeRequestNumber() async throws {
    let path = "POST projects/7/merge_requests/12/approve?sha="
    let tools = GitLabStub.serve(host: "community.test", allowsWrites: true, [
        path + sha1: #"{"approved":true,"user_has_approved":true}"#,
        path + sha2: #"{"approved":true,"user_has_approved":false}"#,
        path + sha3: #"{"iid":99,"approved":true}"#,
    ])
    for sha in [sha1, sha2, sha3] {
        let reply = await tools.call("gitlab_approve_merge_request", ["project": "7", "iid": 12, "sha": .string(sha)])
        #expect((reply.isError == true) == (sha != sha1))
    }
}
