import Foundation
import MCP
@testable import StudioServers
import Testing

/// GitHub's tools against a stand-in GitHub Enterprise at `host` (its API under /api/v3), one host per test.
private func gitHub(_ host: String, _ routes: [String: [String: CIReply]], token: String = "t", accepts: String? = nil,
                    savedToken: (@Sendable () -> String?)? = nil) -> GitHubTools {
    GitHubTools(apiURL: "https://\(host)", token: token, repository: "o/app",
                session: CIStub.session(routes, token: accepts.map { (host, $0) }), savedToken: savedToken)
}

private let sha1 = String(repeating: "1", count: 40)
private let sha2 = String(repeating: "2", count: 40)
private let sha3 = String(repeating: "3", count: 40)

private func run(_ id: Int, _ name: String = "CI", workflow: Int = 1, sha: String = sha1, branch: String = "main", status: String = "completed",
                 conclusion: String? = "success", attempt: Int = 1, created: String = "2026-12-16T10:00:00Z", started: String = "2026-12-16T10:00:10Z",
                 updated: String = "2026-12-16T10:05:10Z") -> String {
    #"{"id":\#(id),"name":"\#(name)","workflow_id":\#(workflow),"head_sha":"\#(sha)","head_branch":"\#(branch)","event":"push","status":"\#(status)","conclusion":\#(conclusion.map { "\"\($0)\"" } ?? "null"),"run_attempt":\#(attempt),"run_number":\#(id),"created_at":"\#(created)","run_started_at":"\#(started)","updated_at":"\#(updated)","html_url":"https://gh.test/o/app/actions/runs/\#(id)","actor":{"login":"ann"},"display_title":"Change \#(id)"}"#
}

private func job(_ id: Int, _ name: String = "test", conclusion: String = "failure", failedStep: String? = "Run tests", started: String = "2026-12-16T10:00:20Z",
                 completed: String = "2026-12-16T10:04:00Z", created: String = "2026-12-16T10:00:15Z") -> String {
    let steps = [#"{"name":"Checkout","conclusion":"success","number":1}"#] + (failedStep.map { [#"{"name":"\#($0)","conclusion":"failure","number":2}"#] } ?? [])
    return #"{"id":\#(id),"name":"\#(name)","status":"completed","conclusion":"\#(conclusion)","created_at":"\#(created)","started_at":"\#(started)","completed_at":"\#(completed)","html_url":"https://gh.test/o/app/actions/runs/1/job/\#(id)","runner_name":"r1","steps":[\#(steps.joined(separator: ","))]}"#
}

private func runs(_ list: [String], total: Int? = nil) -> CIReply {
    CIReply(body: #"{"total_count":\#(total ?? list.count),"workflow_runs":[\#(list.joined(separator: ","))]}"#)
}

private func jobs(_ list: [String]) -> CIReply { CIReply(body: #"{"total_count":\#(list.count),"jobs":[\#(list.joined(separator: ","))]}"#) }

private let created = "created=2026-12-10T00:00:00Z..2026-12-17T00:00:00Z"

private let log = "\u{FEFF}2026-12-16T10:00:20.1234567Z ##[group]Run swift test\n2026-12-16T10:00:20.2Z swift test\n2026-12-16T10:00:21.0Z ##[endgroup]\n"
    + (1...40).map { "2026-12-16T10:01:00.0000000Z line \($0)" }.joined(separator: "\n")
    + "\n2026-12-16T10:03:59.0000000Z \u{1B}[31mFAIL: testCheckout\u{1B}[0m\n2026-12-16T10:04:00.0000000Z ##[error]Process completed with exit code 1.\n"

@Test func gitHubToolsAreReadOnly() {
    let tools = GitHubTools(token: "").tools
    #expect(tools.map(\.name) == ["github_ci_status", "github_ci_errors", "github_slow_jobs", "github_ci_stats", "github_runs", "github_releases", "github_job_log", "github_get_pull_request", "github_pull_request_files", "github_pull_request_comments", "github_review_threads", "github_review_status"])
    #expect(tools.allSatisfy { $0.annotations.readOnlyHint == true })
    for name in ["github_ci_errors", "github_slow_jobs", "github_ci_stats", "github_runs"] {
        guard case .object(let schema)? = tools.first(where: { $0.name == name })?.inputSchema, case .object(let properties)? = schema["properties"] else {
            Issue.record("\(name) has no properties")
            continue
        }
        #expect(properties["since"] != nil && properties["until"] != nil && properties["workflow"] != nil, "\(name)")
    }
}

@Test func gitHubAPIRootsForGitHubAndEnterprise() {
    #expect(GitHubTools.apiBase("").absoluteString == "https://api.github.com/")
    #expect(GitHubTools.apiBase("github.com").absoluteString == "https://api.github.com/")
    #expect(GitHubTools.apiBase("https://api.github.com/").absoluteString == "https://api.github.com/")
    #expect(GitHubTools.apiBase("github.acme.com").absoluteString == "https://github.acme.com/api/v3/")
    #expect(GitHubTools.apiBase("https://github.acme.com/api/v3").absoluteString == "https://github.acme.com/api/v3/")
    #expect(GitHubTools.apiBase("https://api.acme.ghe.com").absoluteString == "https://api.acme.ghe.com/")
    #expect(GitHubTools.webHost(of: GitHubTools.apiBase("")) == "github.com")
    #expect(GitHubTools.webHost(of: GitHubTools.apiBase("github.acme.com")) == "github.acme.com")
    #expect(GitHubTools.webHost(of: GitHubTools.apiBase("https://api.acme.ghe.com")) == "acme.ghe.com")
}

@Test func gitHubRepositoryComesFromTheArgumentOrTheRemote() throws {
    let tools = GitHubTools(token: "")
    #expect(throws: (any Error).self) { try tools.repository(.init([:])) }
    #expect(try tools.repository(.init(["repo": "https://github.com/o/app.git"])) == "o/app")
    #expect(try tools.repository(.init(["repo": "git@github.com:o/app.git"])) == "o/app")
    #expect(try tools.repository(.init(["repo": "https://github.com/o/app/pull/12"])) == "o/app")
    #expect(throws: (any Error).self) { try tools.repository(.init(["repo": "app"])) }
    let config = """
        [core]
        \tbare = false
        [remote "upstream"]
        \turl = https://github.com/up/app.git
        [remote "origin"]
        \turl = git@github.com:me/app.git
        [remote "lab"]
        \turl = https://gitlab.acme.com/g/app.git
        """
    #expect(GitSignIn.repositories(inGitConfig: config, on: "github.com") == ["me/app", "up/app"])
    #expect(GitSignIn.repositories(inGitConfig: config, on: "gitlab.acme.com") == ["g/app"])
    #expect(GitSignIn.repository(ofRemote: "ssh://git@github.com/o/app") == "o/app")
}

@Test func gitHubCIErrorsGroupFailedJobsWithStepsLogsAndFlakyOnes() async throws {
    let tools = gitHub("errors.gh.test", [
        "errors.gh.test": [
            "repos/o/app/actions/runs?\(created)&page=1&per_page=100&status=completed": runs([
                run(30, sha: sha3, conclusion: "failure", updated: "2026-12-16T10:05:00Z"),
                run(29, sha: sha3, conclusion: "success"),
                run(28, sha: sha2, branch: "feature", conclusion: "failure", created: "2026-12-14T10:00:00Z"),
                run(27, "Lint", workflow: 2, sha: sha2, branch: "feature", conclusion: "startup_failure"),
                run(26, sha: sha1, conclusion: "success", attempt: 2),
            ]),
            "repos/o/app/actions/runs/30/jobs?per_page=100": jobs([job(3001), job(3002, "build", conclusion: "success", failedStep: nil)]),
            "repos/o/app/actions/runs/28/jobs?per_page=100": jobs([job(2801, completed: "2026-12-14T10:04:00Z")]),
            "repos/o/app/actions/runs/27/jobs?per_page=100": jobs([]),
            // Run 26 passed on its second attempt: its first one's failure is flaky.
            "repos/o/app/actions/runs/26/attempts/1/jobs?per_page=100": jobs([job(2601, completed: "2026-12-15T10:04:00Z")]),
            "repos/o/app/actions/jobs/3001/logs": CIReply(status: 302, headers: ["Location": "https://blob.gh.test/logs/3001?sig=abc"]),
        ],
        "blob.gh.test": ["logs/3001?sig=abc": CIReply(body: log)],
    ])
    let answer = try ciObject(await tools.call("github_ci_errors", ["lines": 5].merging(ciWeek) { a, _ in a }))
    #expect(answer["repo"] as? String == "o/app" && answer["runs"] as? Int == 5 && answer["failed_runs"] as? Int == 3)
    let groups = try #require(answer["groups"] as? [[String: Any]])
    #expect(groups.map { $0["job"] as? String } == ["test", "(startup_failure — no job failed)"])
    let test = groups[0]
    #expect(test["workflow"] as? String == "CI" && test["count"] as? Int == 3)
    #expect(test["failed_steps"] as? [String: Int] == ["Run tests": 3])
    #expect(test["branches"] as? [String] == ["main", "feature"])
    #expect(test["flaky"] as? Bool == true && test["flaky_failures"] as? Int == 2)
    #expect(test["first"] as? String == "2026-12-14T10:04:00Z" && test["last"] as? String == "2026-12-16T10:04:00Z")
    let latest = try #require(test["latest"] as? [String: Any])
    #expect(latest["job_id"] as? Int == 3001 && latest["run_id"] as? Int == 30 && latest["sha"] as? String == "3333333")
    let tail = try #require(test["log_tail"] as? String)
    #expect(tail == "… 39 earlier lines\nline 38\nline 39\nline 40\nFAIL: testCheckout\nerror: Process completed with exit code 1.", "\(tail)")
    #expect(groups[1]["workflow"] as? String == "Lint" && groups[1]["log_tail"] == nil)
    // The log's storage got the range of the end, and never GitHub's token.
    let blob = try #require(CIStub.headers(to: "blob.gh.test").first)
    #expect(blob["Authorization"] == nil && blob["Range"] == "bytes=-\(GitLabTools.logBytes)")
    #expect(CIStub.headers(to: "errors.gh.test").first?["Authorization"] == "Bearer t")
}

@Test func gitHubLogsLoseTimestampsAndGroupMarkers() {
    let plain = GitHubTools.plainLog(log)
    #expect(plain.hasPrefix("Run swift test\nswift test\nline 1\n"))
    #expect(plain.contains("error: Process completed") && !plain.contains("2026-12-16T") && !plain.contains("##["))
}

@Test func gitHubSlowJobsRankWorkflowsAndJobs() async throws {
    let tools = gitHub("slow.gh.test", ["slow.gh.test": [
        "repos/o/app/actions/runs?\(created)&page=1&per_page=100&status=completed": runs([
            run(2, created: "2026-12-16T10:00:00Z", started: "2026-12-16T10:01:00Z", updated: "2026-12-16T10:11:00Z"),
            run(1, conclusion: "failure", created: "2026-12-15T10:00:00Z", started: "2026-12-15T10:00:10Z", updated: "2026-12-15T10:05:10Z"),
            run(3, "Docs", workflow: 3, conclusion: "cancelled"),
        ]),
        "repos/o/app/actions/runs/2/jobs?per_page=100": jobs([
            job(21, conclusion: "success", failedStep: nil, started: "2026-12-16T10:01:00Z", completed: "2026-12-16T10:09:20Z", created: "2026-12-16T10:00:30Z"),
            job(22, "lint", conclusion: "success", failedStep: nil, started: "2026-12-16T10:01:00Z", completed: "2026-12-16T10:01:30Z"),
            job(23, "deploy", conclusion: "skipped", failedStep: nil),
        ]),
        "repos/o/app/actions/runs/1/jobs?per_page=100": jobs([
            job(11, started: "2026-12-15T10:00:10Z", completed: "2026-12-15T10:03:30Z", created: "2026-12-15T10:00:00Z"),
            job(12, "lint", conclusion: "success", failedStep: nil, started: "2026-12-15T10:00:10Z", completed: "2026-12-15T10:00:30Z"),
        ]),
    ]])
    let answer = try ciObject(await tools.call("github_slow_jobs", ciWeek))
    #expect(answer["runs"] as? Int == 2 && answer["jobs_from_runs"] as? Int == 2)
    let workflows = try #require(answer["workflows"] as? [[String: Any]])
    #expect(workflows.count == 1 && workflows[0]["workflow"] as? String == "CI")
    #expect(workflows[0]["duration_s"] as? [String: Int] == ["count": 2, "avg": 450, "p95": 600, "max": 600])
    #expect(workflows[0]["queued_s"] as? [String: Int] == ["count": 2, "avg": 35, "p95": 60, "max": 60])
    let slowest = try #require(answer["slowest_jobs"] as? [[String: Any]])
    #expect(slowest.map { $0["job"] as? String } == ["test", "lint"])
    #expect(slowest[0]["duration_s"] as? [String: Int] == ["count": 2, "avg": 350, "p95": 500, "max": 500])
    #expect(slowest[0]["queued_s"] as? [String: Int] == ["count": 2, "avg": 20, "p95": 30, "max": 30])
    #expect((slowest[0]["slowest"] as? [String: Any])?["id"] as? Int == 21 && (slowest[0]["slowest"] as? [String: Any])?["head_branch"] as? String == "main")
}

@Test func gitHubCIStatsReadEveryPageAndCompare() async throws {
    let page1 = (0..<100).map { run(1000 - $0) }
    let page2 = (0..<40).map { run(800 - $0, branch: "dev", conclusion: "failure") } + (0..<10).map { run(700 - $0, "Docs", workflow: 3, conclusion: "cancelled") }
    let tools = gitHub("stats.gh.test", ["stats.gh.test": [
        "repos/o/app/actions/runs?\(created)&page=1&per_page=100": runs(page1, total: 150),
        "repos/o/app/actions/runs?\(created)&page=2&per_page=100": runs(page2, total: 150),
        "repos/o/app/actions/runs?created=2026-12-03T00:00:00Z..2026-12-10T00:00:00Z&page=1&per_page=100": runs((0..<10).map { run(100 - $0) }),
    ]])
    let answer = try ciObject(await tools.call("github_ci_stats", ciWeek))
    #expect(answer["runs"] as? Int == 150)
    #expect(answer["by_conclusion"] as? [String: Int] == ["success": 100, "failure": 40, "cancelled": 10])
    #expect(answer["success_rate"] as? Double == 71.4)
    let branches = try #require(answer["by_branch"] as? [[String: Any]])
    #expect(branches.map { $0["branch"] as? String } == ["main", "dev"] && branches[1]["failed"] as? Int == 40 && branches[1]["success_rate"] as? Double == 0)
    let workflows = try #require(answer["by_workflow"] as? [[String: Any]])
    #expect(workflows.map { $0["workflow"] as? String } == ["CI", "Docs"])
    #expect((answer["previous"] as? [String: Any])?["success_rate"] as? Double == 100)
    let change = try #require(answer["change"] as? [String: Any])
    #expect(change["runs"] as? Int == 140 && change["success_rate"] as? Double == -28.6)
    #expect(!CIStub.requests(to: "stats.gh.test").contains { $0.contains("page=3") })
}

@Test func gitHubCIStatusNamesWhatFailsOnACommit() async throws {
    let routes: [String: CIReply] = [
        "repos/o/app": #"{"default_branch":"main"}"#,
        "repos/o/app/commits/main": #"{"sha":"\#(sha3)"}"#,
        "repos/o/app/pulls/5": #"{"state":"open","head":{"sha":"\#(sha3)","ref":"feature"}}"#,
        "repos/o/app/actions/runs?head_sha=\(sha3)&per_page=100": runs([
            run(31, sha: sha3), run(30, sha: sha3, conclusion: "failure"), run(27, "Lint", workflow: 2, sha: sha3, conclusion: "failure"),
        ]),
        "repos/o/app/actions/runs/27/jobs?per_page=100": jobs([job(2701, "eslint", failedStep: "Lint"), job(2702, "prettier", conclusion: "success", failedStep: nil)]),
        "repos/o/app/commits/\(sha3)/check-runs?per_page=100": #"{"check_runs":[{"name":"sonar","app":{"slug":"sonarcloud"},"status":"completed","conclusion":"failure","html_url":"https://sonar.test/1","output":{"title":"Quality gate failed"}},{"name":"test","app":{"slug":"github-actions"},"status":"completed","conclusion":"success"}]}"#,
        "repos/o/app/commits/\(sha3)/status": #"{"state":"failure","total_count":1,"statuses":[{"context":"ci/jenkins","state":"error","description":"Broken","target_url":"https://j.test/1"}]}"#,
    ]
    let tools = gitHub("status.gh.test", ["status.gh.test": routes])
    for arguments in [[:], ["pull_request": 5]] as [[String: Value]] {
        let answer = try ciObject(await tools.call("github_ci_status", arguments))
        #expect(answer["sha"] as? String == "3333333" && answer["verdict"] as? String == "failing")
        if arguments["pull_request"] != nil { #expect(answer["head_sha"] as? String == sha3) }
        let runs = try #require(answer["workflow_runs"] as? [[String: Any]])
        // CI's re-run passed: its latest run counts. Lint failed, with its failed job and step.
        #expect(runs.map { $0["name"] as? String } == ["CI", "Lint"] && runs.map { $0["conclusion"] as? String } == ["success", "failure"])
        let failed = try #require(runs[1]["failed_jobs"] as? [[String: Any]])
        #expect(failed.map { $0["name"] as? String } == ["eslint"] && failed[0]["failed_steps"] as? [String] == ["Lint"])
        #expect(answer["checks"] as? [String: Int] == ["failure": 1, "success": 1])
        let checks = try #require(answer["failing_checks"] as? [[String: Any]])
        #expect(checks.count == 1 && checks[0]["app"] as? String == "sonarcloud" && checks[0]["title"] as? String == "Quality gate failed")
        #expect(((answer["statuses"] as? [String: Any])?["failing"] as? [[String: Any]])?.first?["context"] as? String == "ci/jenkins")
    }
    #expect(GitHubTools.verdict([]) == "nothing ran" && GitHubTools.verdict(["success", "in_progress"]) == "running" && GitHubTools.verdict(["success"]) == "passing")
}

@Test func gitHubRunsReleasesAndJobLogs() async throws {
    let tools = gitHub("lists.gh.test", ["lists.gh.test": [
        "repos/o/app/actions/workflows?per_page=100": #"{"workflows":[{"id":7,"name":"Release","path":".github/workflows/release.yml"}]}"#,
        "repos/o/app/actions/workflows/7/runs?actor=ann&branch=main&\(created)&page=1&per_page=5": runs([run(9, "Release")], total: 12),
        "repos/o/app/actions/workflows/ci.yml/runs?\(created)&page=1&per_page=30": runs([run(8)]),
        "repos/o/app/releases?per_page=10": #"[{"tag_name":"v2","name":"Two","published_at":"2026-12-15T09:00:00Z","prerelease":true,"draft":false,"author":{"login":"ann"},"assets":[{},{}],"html_url":"https://gh.test/r/v2"},{"tag_name":"v1","name":"One","draft":false,"prerelease":false,"assets":[]}]"#,
        "repos/o/app/actions/runs?branch=v2&per_page=20": runs([run(40, "Release", branch: "v2", conclusion: "failure"), run(39, "Release", branch: "v2")]),
        "repos/o/app/actions/runs?branch=v1&per_page=20": runs([]),
        // GitHub Enterprise may serve the log itself.
        "repos/o/app/actions/jobs/77/logs": CIReply(body: log),
    ]])
    let listed = try ciObject(await tools.call("github_runs", ["workflow": "release", "branch": "main", "actor": "ann", "limit": 5].merging(ciWeek) { a, _ in a }))
    #expect(listed["total_count"] as? Int == 12)
    let first = try #require((listed["runs"] as? [[String: Any]])?.first)
    #expect(first["id"] as? Int == 9 && first["actor"] as? String == "ann" && first["duration_s"] as? Int == 300 && first["head_sha"] as? String == "1111111")
    let byFile = await tools.call("github_runs", ["workflow": ".github/workflows/ci.yml"].merging(ciWeek) { a, _ in a })
    #expect(byFile.isError != true)
    let unknown = await tools.call("github_runs", ["workflow": "Nightly"].merging(ciWeek) { a, _ in a })
    #expect(unknown.isError == true && ciText(unknown).contains("it has Release"))

    let releases = try #require(try JSONSerialization.jsonObject(with: Data(ciText(await tools.call("github_releases", [:])).utf8)) as? [[String: Any]])
    #expect(releases.map { $0["tag_name"] as? String } == ["v2", "v1"])
    #expect(releases[0]["prerelease"] as? Bool == true && releases[0]["assets"] as? Int == 2 && releases[0]["author"] as? String == "ann")
    // The newest run of each workflow on the tag.
    #expect((releases[0]["builds"] as? [[String: Any]])?.map { $0["conclusion"] as? String } == ["failure"])
    #expect(releases[1]["builds"] as? String == "No workflow ran for the tag.")

    let tail = ciText(await tools.call("github_job_log", ["job_id": 77, "lines": 2]))
    #expect(tail == "… 42 earlier lines\nFAIL: testCheckout\nerror: Process completed with exit code 1.", "\(tail)")
    let grep = ciText(await tools.call("github_job_log", ["job_id": 77, "grep": "fail|line 7$"]))
    #expect(grep == "9: line 7\n43: FAIL: testCheckout", "\(grep)")
}

@Test func gitHubSaysWhenTheRateLimitIsSpent() async throws {
    let reset = Int(Date.now.timeIntervalSince1970) + 600
    let tools = gitHub("limit.gh.test", ["limit.gh.test": [
        "repos/o/app/actions/runs?\(created)&page=1&per_page=100&status=completed": CIReply(
            status: 403, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-limit": "60", "x-ratelimit-reset": String(reset)],
            body: #"{"message":"API rate limit exceeded"}"#),
        "repos/o/app/actions/runs?\(created)&page=1&per_page=100": CIReply(status: 429, headers: ["retry-after": "30"], body: #"{"message":"secondary rate limit"}"#),
    ]], token: "")
    let spent = await tools.call("github_ci_errors", ciWeek)
    #expect(spent.isError == true)
    let text = ciText(spent)
    #expect(text.contains("rate limit is spent: 60 requests an hour") && text.contains(ToolPeriod.iso(Date(timeIntervalSince1970: TimeInterval(reset)))))
    #expect(text.contains("in 10 min") && text.contains("GITHUB_TOKEN"), "\(text)")
    let secondary = ciText(await tools.call("github_ci_stats", ciWeek))
    #expect(secondary.contains("secondary rate limit") && secondary.contains("wait 30 seconds"))
}

@Test func gitHubTriesTheNextTokenWhenOneIsTurnedDown() async throws {
    let tools = gitHub("tokens.gh.test", ["tokens.gh.test": ["repos/o/app/releases?per_page=10": "[]"]], token: "stale", accepts: "good", savedToken: { "good" })
    let answer = await tools.call("github_releases", [:])
    #expect(answer.isError != true && ciText(answer) == "[]")
    #expect(CIStub.headers(to: "tokens.gh.test").map { $0["Authorization"] } == ["Bearer stale", "Bearer good"])
    // The one that worked stays.
    _ = await tools.call("github_releases", [:])
    #expect(CIStub.headers(to: "tokens.gh.test").last?["Authorization"] == "Bearer good")

    let refused = gitHub("refused.gh.test", ["refused.gh.test": [:]], token: "stale", accepts: "good")
    let text = ciText(await refused.call("github_releases", [:]))
    #expect(text.contains("didn't accept GITHUB_TOKEN") && text.contains("Bad credentials"), "\(text)")
}

@Test func aFailedJobsTailEndsAtItsLastError() {
    let log = GitHubTools.plainLog("""
    2026-12-10T15:36:40.1Z ##[group]Run swift test
    2026-12-10T15:36:41.1Z ✘ Test aTest failed
    2026-12-10T15:36:42.1Z ##[error]Process completed with exit code 1.
    2026-12-10T15:36:43.1Z Post job cleanup.
    2026-12-10T15:36:44.1Z Cleaning up orphan processes
    """)
    let cut = GitHubTools.untilFailure(log)
    #expect(cut.hasSuffix("error: Process completed with exit code 1.") && cut.contains("✘ Test aTest failed") && !cut.contains("orphan"))
    #expect(GitHubTools.untilFailure("no errors here\nat all") == "no errors here\nat all")
}

@Test func gitHubCreatesPullRequestsOnlyWithWriteAccess() async throws {
    let name = "github_create_pull_request"
    let host = "create.gh.test"
    let route = "POST repos/o/app/pulls"
    let session = CIStub.session([host: [
        route: CIReply(status: 201, body: #"{"number":42,"html_url":"https://create.gh.test/o/app/pull/42","draft":true}"#),
        "POST repos/o/denied/pulls": CIReply(status: 401),
        "POST repos/o/duplicate/pulls": CIReply(status: 422),
        "POST repos/o/invalid/pulls": CIReply(status: 201, body: "{}"),
    ]])
    let args: [String: Value] = ["head": "author:feature/a+b", "base": "main", "title": "Fix #1", "body": "Hello\n\n  * change", "draft": true]
    let read = GitHubTools(apiURL: host, token: "t", repository: "o/app", session: session)
    #expect(await read.call(name, args).isError == true)
    let tools = GitHubTools(apiURL: host, token: "t", repository: "o/app", allowsWrites: true, session: session, savedToken: { "other" })
    let tool = try #require(tools.tools.first { $0.name == name })
    #expect(tool.annotations.readOnlyHint == false && tool.annotations.openWorldHint == true)
    for key in ["head", "base", "title", "repo", "draft"] {
        var invalid = args
        invalid[key] = " "
        #expect(await tools.call(name, invalid).isError == true)
    }
    var same = args
    same["head"] = "main"
    #expect(await tools.call(name, same).isError == true)
    #expect(CIStub.requests(to: host).isEmpty)
    let result = try ciObject(await tools.call(name, args))
    #expect(result["number"] as? Int == 42)
    #expect(result["html_url"] as? String == "https://create.gh.test/o/app/pull/42")
    let payload = try JSONDecoder().decode([String: Value].self, from: CIStub.lastBody(host))
    #expect(payload == args)
    for repo in ["denied", "duplicate", "invalid"] {
        let response = await tools.call(name, ["repo": .string("o/" + repo), "title": "Fix", "head": "fix", "base": "main"])
        #expect(response.isError == true)
    }
    #expect(CIStub.requests(to: host) == [route, "POST repos/o/denied/pulls", "POST repos/o/duplicate/pulls", "POST repos/o/invalid/pulls"])
}

@Test func gitHubMergeRequiresWritesAndTheReviewedCommit() async throws {
    let name = "github_merge_pull_request"
    let host = "merge.gh.test"
    let path = "PUT repos/o/app/pulls/"
    let session = CIStub.session([host: [
        path + "42/merge": CIReply(body: #"{"merged":true,"sha":"\#(sha2)"}"#),
        path + "43/merge": CIReply(status: 409),
        path + "44/merge": CIReply(body: #"{"merged":false}"#),
        path + "45/merge": CIReply(status: 401),
    ]])
    let review = GitHubTools(apiURL: host, token: "t", repository: "o/app", allowsApprovals: true, session: session)
    var args: [String: Value] = ["pull_request": 42, "sha": .string(sha1), "merge_method": "squash"]
    #expect(!review.tools.contains { $0.name == name })
    #expect(await review.call(name, args).isError == true)
    let tools = GitHubTools(apiURL: host, token: "t", repository: "o/app", allowsWrites: true, session: session, savedToken: { "other" })
    #expect(tools.tools.first { $0.name == name }?.annotations.destructiveHint == true)
    for key in ["sha", "merge_method", "pull_request"] {
        var invalid = args
        invalid[key] = "bad"
        #expect(await tools.call(name, invalid).isError == true)
    }
    #expect(CIStub.requests(to: host).isEmpty)
    let result = try ciObject(await tools.call(name, args))
    #expect(result["sha"] as? String == sha2)
    let body = try JSONDecoder().decode([String: String].self, from: CIStub.lastBody(host))
    #expect(body == ["sha": sha1, "merge_method": "squash"])
    args["merge_method"] = nil
    for number in 43...45 {
        args["pull_request"] = .int(number)
        #expect(await tools.call(name, args).isError == true)
    }
    #expect(CIStub.requests(to: host) == (42...45).map { path + String($0) + "/merge" })
}

@Test func gitHubApprovalsRequireWriteAccessAndTheReviewedCommit() async throws {
    let name = "github_approve_pull_request"
    let host = "reviews.gh.test"
    let path = "repos/o/app/pulls/42"
    let session = CIStub.session([host: [
        path: #"{"state":"open","head":{"sha":"\#(sha1)"}}"#,
        "POST " + path + "/reviews": CIReply(status: 201, body: #"{"id":7,"state":"APPROVED","commit_id":"\#(sha1)","user":{"login":"alice"}}"#),
        "repos/o/app/pulls/43": #"{"state":"closed"}"#,
        "repos/o/app/pulls/44": CIReply(status: 401),
    ]])
    let read = GitHubTools(apiURL: host, token: "t", repository: "o/app", session: session)
    var args: [String: Value] = ["pull_request": 42, "sha": .string(sha1)]
    #expect(await read.call(name, args).isError == true)
    let tools = GitHubTools(apiURL: host, token: "t", repository: "o/app", allowsApprovals: true, session: session, savedToken: { "other" })
    let approval = try #require(tools.tools.first { $0.name == name })
    #expect(approval.annotations.readOnlyHint == false && approval.annotations.openWorldHint == true)
    #expect(await tools.call(name, ["pull_request": 42]).isError == true)
    #expect(CIStub.requests(to: host).isEmpty)
    let result = try ciObject(await tools.call(name, args))
    #expect(result["reviewer"] as? String == "alice")
    #expect(result["commit_id"] as? String == sha1)
    args["sha"] = .string(sha2)
    #expect(await tools.call(name, args).isError == true)
    args["pull_request"] = 43
    #expect(await tools.call(name, args).isError == true)
    args["pull_request"] = 44
    #expect(await tools.call(name, args).isError == true)
    #expect(CIStub.requests(to: host) == [path, "POST " + path + "/reviews", path, "repos/o/app/pulls/43", "repos/o/app/pulls/44"])
}

@Test func gitHubReviewReadsTheFilesAndDiscussionOfOneHead() async throws {
    let host = "reviews.example.com"
    let path = "repos/o/app/pulls/5"
    let routes: [String: CIReply] = [
        path: #"{"title":"Repair","state":"open","head":{"sha":"\#(sha1)","ref":"fix"},"base":{"ref":"main"}}"#,
        path + "/files?page=1&per_page=30": #"[{"filename":"File.swift","patch":"+fixed"}]"#,
        path + "/comments?page=1&per_page=30": #"[{"body":"Inline note"}]"#,
        path + "/reviews?page=1&per_page=30": #"[{"state":"APPROVED"}]"#,
        "repos/o/app/issues/5/comments?page=1&per_page=30": #"[{"body":"Issue note"}]"#
    ]
    let tools = gitHub(host, [host: routes])
    let info = ciText(await tools.call("github_get_pull_request", ["pull_request": 5]))
    #expect(info.contains(sha1) && info.contains("Repair"))
    let files = ciText(await tools.call("github_pull_request_files", ["pull_request": 5]))
    #expect(files.contains("File.swift") && files.contains("+fixed"))
    let comments = ciText(await tools.call("github_pull_request_comments", ["pull_request": 5]))
    #expect(comments.contains("Inline note") && comments.contains("APPROVED") && comments.contains("Issue note"))
}
