import Foundation
import MCP
@testable import StudioServers
import Testing

private func gitLab(_ host: String, _ routes: [String: CIReply]) -> GitLabTools {
    GitLabTools(host: host, token: "t", allowsWrites: false, session: CIStub.session([host: routes]))
}

private let sha1 = String(repeating: "1", count: 40)

@Test func compactGroupReportKeepsAllOneHundredProjects() async throws {
    let rows = (1...100).map { id in
        #"{"id":\#(id),"path_with_namespace":"base/example/sub/project-\#(id)","description":"\#(String(repeating: "x", count: 300))","last_activity_at":"2026-12-23T09:00:00Z"}"#
    }
    let tools = gitLab("report.test", [
        "groups/base%2Fexample/projects?archived=false&include_subgroups=true&order_by=last_activity_at&page=2&per_page=100&simple=true&with_shared=false": "[\(rows.joined(separator: ","))]"
    ])
    let result = await tools.call("gitlab_list_projects", ["group": "base/example", "compact": true, "limit": 100, "page": 2])
    #expect(result.isError != true)
    let projects = try JSONDecoder().decode([[String: String]].self, from: Data(ciText(result).utf8))
    #expect(projects.count == 100)
    #expect(projects.last?["path_with_namespace"] == "base/example/sub/project-100")
    #expect(projects.last?["last_activity_at"] != nil)
}
private let sha2 = String(repeating: "2", count: 40)

private func job(_ id: Int, _ name: String, stage: String = "test", status: String = "failed", reason: String? = "script_failure", ref: String = "main",
                 sha: String = sha1, finished: String, duration: Double = 60, queued: Double = 5, allowFailure: Bool = false) -> String {
    #"{"id":\#(id),"name":"\#(name)","stage":"\#(stage)","status":"\#(status)","failure_reason":\#(reason.map { "\"\($0)\"" } ?? "null"),"ref":"\#(ref)","created_at":"\#(finished)","started_at":"\#(finished)","finished_at":"\#(finished)","duration":\#(duration),"queued_duration":\#(queued),"allow_failure":\#(allowFailure),"web_url":"https://ci.test/j/\#(id)","commit":{"id":"\#(sha)"},"pipeline":{"id":\#(id / 10),"sha":"\#(sha)"}}"#
}

private func pipeline(_ id: Int, _ status: String, ref: String = "main", created: String = "2026-12-15T10:00:00Z", updated: String = "2026-12-15T10:10:00Z") -> String {
    #"{"id":\#(id),"status":"\#(status)","ref":"\#(ref)","sha":"\#(sha1)","source":"push","created_at":"\#(created)","updated_at":"\#(updated)","web_url":"https://ci.test/p/\#(id)"}"#
}

private let trace = "\u{1B}[32;1m$ make test\u{1B}[0;m\n" + (1...40).map { "line \($0)" }.joined(separator: "\n") + "\nFAIL: TestPay\nERROR: Job failed: exit code 1\n"
private let week = "updated_after=2026-12-10T00:00:00Z&updated_before=2026-12-17T00:00:00Z"

@Test func gitLabPeriodToolsAreReadOnlyAndTakeAPeriod() {
    let tools = GitLabTools(host: "", token: "t", allowsWrites: false).tools
    for name in ["gitlab_ci_errors", "gitlab_slow_jobs", "gitlab_ci_stats", "gitlab_failing_pipelines", "gitlab_list_pipelines", "gitlab_list_jobs", "gitlab_list_deployments"] {
        let tool = tools.first { $0.name == name }
        #expect(tool?.annotations.readOnlyHint == true, "\(name)")
        guard case .object(let schema)? = tool?.inputSchema, case .object(let properties)? = schema["properties"] else {
            Issue.record("\(name) has no properties")
            continue
        }
        #expect(properties["since"] != nil && properties["until"] != nil, "\(name)")
    }
    #expect(Set(tools.map(\.name)).count == tools.count)
}

@Test func gitLabCIErrorsGroupAPeriodsFailuresAndMarkFlakyOnes() async throws {
    let tools = gitLab("errors.test", [
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=failed": """
            [\(job(501, "unit", finished: "2026-12-16T10:00:00Z")),\(job(503, "deploy", stage: "deploy", reason: "runner_system_failure", ref: "release", sha: sha2, finished: "2026-12-15T10:00:00Z")),\
            \(job(502, "unit", ref: "feature", sha: sha2, finished: "2026-12-14T10:00:00Z")),\(job(504, "lint", ref: "feature", finished: "2026-12-14T09:00:00Z", allowFailure: true)),\
            \(job(400, "unit", finished: "2026-12-01T10:00:00Z"))]
            """,
        // The same unit job passed on the first commit: flaky there.
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=success": "[\(job(505, "unit", status: "success", reason: nil, finished: "2026-12-16T11:00:00Z"))]",
        "projects/g%2Fapp/jobs/501/trace": CIReply(body: trace),
        "projects/g%2Fapp/jobs/503/trace": CIReply(body: "Preparing\nERROR: no runner\n"),
    ])
    let answer = try ciObject(await tools.call("gitlab_ci_errors", ["project": "g/app", "lines": 5].merging(ciWeek) { a, _ in a }))
    #expect(answer["failed_jobs"] as? Int == 4)
    #expect((answer["period"] as? [String: String])?["since"] == "2026-12-10T00:00:00Z")
    let groups = try #require(answer["groups"] as? [[String: Any]])
    #expect(groups.map { $0["job"] as? String } == ["unit", "deploy", "lint"])
    let unit = groups[0]
    #expect(unit["count"] as? Int == 2 && unit["failure_reason"] as? String == "script_failure")
    #expect(unit["first"] as? String == "2026-12-14T10:00:00Z" && unit["last"] as? String == "2026-12-16T10:00:00Z")
    #expect(unit["refs"] as? [String] == ["main", "feature"])
    #expect(unit["flaky"] as? Bool == true && unit["flaky_failures"] as? Int == 1)
    let latest = try #require(unit["latest"] as? [String: Any])
    #expect(latest["id"] as? Int == 501 && latest["sha"] as? String == "11111111" && latest["pipeline_id"] as? Int == 50)
    let tail = try #require(unit["log_tail"] as? String)
    #expect(tail.contains("FAIL: TestPay") && !tail.contains("\u{1B}") && tail.split(separator: "\n").count == 6)
    #expect(groups[1]["failure_reason"] as? String == "runner_system_failure" && groups[1]["flaky"] == nil)
    #expect((groups[1]["log_tail"] as? String)?.contains("no runner") == true)
    // Allowed to fail: grouped, without its log.
    #expect(groups[2]["allow_failure"] as? Bool == true && groups[2]["log_tail"] == nil)
    // The last page was short: no second one.
    #expect(!CIStub.requests(to: "errors.test").contains { $0.contains("page=2") })

    // One ref only; and logs can be turned off.
    let main = try ciObject(await tools.call("gitlab_ci_errors", ["project": "g/app", "ref": "main", "logs": 0].merging(ciWeek) { a, _ in a }))
    let mainGroups = try #require(main["groups"] as? [[String: Any]])
    #expect(mainGroups.count == 1 && mainGroups[0]["count"] as? Int == 1 && mainGroups[0]["log_tail"] == nil)
}

@Test func gitLabCIErrorsReadPagesUntilThePeriodIsPassed() async throws {
    // A full page all in the period, then a page that reaches back before it: the third is never asked for.
    let full = (0..<100).map { job(1000 - $0, "unit", finished: "2026-12-16T10:00:00Z") }.joined(separator: ",")
    let older = (0..<100).map { job(800 - $0, "unit", finished: $0 < 10 ? "2026-12-12T10:00:00Z" : "2026-12-01T10:00:00Z") }.joined(separator: ",")
    let tools = gitLab("pages.test", [
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=failed": CIReply(body: "[\(full)]"),
        "projects/g%2Fapp/jobs?page=2&per_page=100&scope[]=failed": CIReply(body: "[\(older)]"),
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=success": "[]",
    ])
    let answer = try ciObject(await tools.call("gitlab_ci_errors", ["project": "g/app", "logs": 0].merging(ciWeek) { a, _ in a }))
    #expect(answer["failed_jobs"] as? Int == 110 && answer["note"] == nil)
    #expect(!CIStub.requests(to: "pages.test").contains { $0.contains("page=3") })
}

@Test func gitLabCIErrorsSayWhenNothingFailed() async throws {
    let tools = gitLab("calm.test", ["projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=failed": "[]"])
    let answer = try ciObject(await tools.call("gitlab_ci_errors", ["project": "g/app"].merging(ciWeek) { a, _ in a }))
    #expect((answer["note"] as? String)?.contains("No job failed") == true && answer["groups"] == nil)
}

@Test func gitLabSlowJobsRankByThe95thPercentile() async throws {
    let tools = gitLab("slow.test", [
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=success": """
            [\(job(601, "build", stage: "build", status: "success", reason: nil, finished: "2026-12-16T10:00:00Z", duration: 100, queued: 5)),\
            \(job(602, "build", stage: "build", status: "success", reason: nil, finished: "2026-12-15T10:00:00Z", duration: 200, queued: 50)),\
            \(job(603, "unit", status: "success", reason: nil, finished: "2026-12-15T09:00:00Z", duration: 30, queued: 1))]
            """,
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=failed": "[\(job(604, "unit", finished: "2026-12-14T10:00:00Z", duration: 600, queued: 2))]",
        "projects/g%2Fapp/pipelines?page=1&per_page=100&\(week)":
            "[\(pipeline(1, "success")),\(pipeline(2, "failed", updated: "2026-12-15T10:20:00Z")),\(pipeline(3, "running", updated: "2026-12-15T12:00:00Z"))]",
    ])
    let answer = try ciObject(await tools.call("gitlab_slow_jobs", ["project": "g/app"].merging(ciWeek) { a, _ in a }))
    #expect(answer["jobs_read"] as? Int == 4)
    let jobs = try #require(answer["slowest_jobs"] as? [[String: Any]])
    #expect(jobs.map { $0["job"] as? String } == ["unit", "build"])
    #expect(jobs[0]["duration_s"] as? [String: Int] == ["count": 2, "avg": 315, "p95": 600, "max": 600])
    #expect((jobs[0]["slowest"] as? [String: Any])?["id"] as? Int == 604 && (jobs[0]["slowest"] as? [String: Any])?["seconds"] as? Int == 600)
    #expect(jobs[1]["queued_s"] as? [String: Int] == ["count": 2, "avg": 28, "p95": 50, "max": 50])
    let pipelines = try #require(answer["pipelines"] as? [String: Any])
    #expect(pipelines["duration_s"] as? [String: Int] == ["count": 2, "avg": 900, "p95": 1200, "max": 1200])
    #expect((pipelines["slowest"] as? [String: Any])?["id"] as? Int == 2)
}

@Test func gitLabCIStatsCompareWithThePeriodBefore() async throws {
    let tools = gitLab("stats.test", [
        "projects/g%2Fapp/pipelines?page=1&per_page=100&\(week)": """
            [\(pipeline(5, "success")),\(pipeline(6, "success", updated: "2026-12-15T10:20:00Z")),\(pipeline(7, "failed")),\
            \(pipeline(8, "failed", ref: "dev")),\(pipeline(9, "running", ref: "dev"))]
            """,
        "projects/g%2Fapp/pipelines?page=1&per_page=100&updated_after=2026-12-03T00:00:00Z&updated_before=2026-12-10T00:00:00Z":
            "[\(pipeline(1, "success", created: "2026-12-05T10:00:00Z", updated: "2026-12-05T10:05:00Z")),\(pipeline(2, "success", created: "2026-12-05T10:00:00Z", updated: "2026-12-05T10:05:00Z"))]",
    ])
    let answer = try ciObject(await tools.call("gitlab_ci_stats", ["project": "g/app"].merging(ciWeek) { a, _ in a }))
    #expect(answer["pipelines"] as? Int == 5)
    #expect(answer["by_status"] as? [String: Int] == ["success": 2, "failed": 2, "running": 1])
    #expect(answer["success_rate"] as? Double == 50)
    let refs = try #require(answer["by_ref"] as? [[String: Any]])
    #expect(refs.map { $0["ref"] as? String } == ["main", "dev"])
    #expect(refs[0]["pipelines"] as? Int == 3 && refs[0]["failed"] as? Int == 1 && refs[0]["success_rate"] as? Double == 66.7)
    let previous = try #require(answer["previous"] as? [String: Any])
    #expect(previous["success_rate"] as? Double == 100 && (previous["period"] as? [String: String])?["since"] == "2026-12-03T00:00:00Z")
    let change = try #require(answer["change"] as? [String: Any])
    #expect(change["pipelines"] as? Int == 3 && change["success_rate"] as? Double == -50 && change["p95_s"] as? Double == 900)
}

@Test func gitLabListsTakeAPeriodAndKeepTheirDefaultsWithout() async throws {
    let tools = gitLab("lists-period.test", [
        "projects/g%2Fapp/pipelines?per_page=20&\(week)": "[\(pipeline(5, "success"))]",
        "projects/g%2Fapp/deployments?environment=production&order_by=updated_at&per_page=20&sort=desc&\(week)": "[]",
        "projects/g%2Fapp/jobs?page=1&per_page=100&scope[]=failed":
            "[\(job(501, "unit", finished: "2026-12-16T10:00:00Z")),\(job(400, "unit", finished: "2026-12-01T10:00:00Z"))]",
        "projects/g%2Fapp/pipelines?per_page=100&ref=main&\(week)": "[\(pipeline(7, "failed")),\(pipeline(8, "success", updated: "2026-12-15T11:00:00Z"))]",
    ])
    let pipelines = await tools.call("gitlab_list_pipelines", ["project": "g/app"].merging(ciWeek) { a, _ in a })
    #expect(pipelines.isError != true && ciText(pipelines).contains("\"id\":5"))
    let deployments = await tools.call("gitlab_list_deployments", ["project": "g/app", "environment": "production"].merging(ciWeek) { a, _ in a })
    #expect(deployments.isError != true && ciText(deployments) == "[]")
    let jobs = await tools.call("gitlab_list_jobs", ["project": "g/app", "status": "failed"].merging(ciWeek) { a, _ in a })
    #expect(ciText(jobs).contains("501") && !ciText(jobs).contains("400"))
    let failing = try ciObject(await tools.call("gitlab_failing_pipelines", ["project": "g/app", "ref": "main"].merging(ciWeek) { a, _ in a }))
    #expect((failing["period"] as? [String: String])?["until"] == "2026-12-17T00:00:00Z")
    #expect((failing["failed"] as? [[String: Any]])?.first?["superseded_by_success"] as? Bool == true)
}

@Test func ciStatsSumUpDurations() {
    #expect(CIStats.summary([]) as? [String: Int] == ["count": 0])
    #expect(CIStats.summary([10, 20, 30, 40]) as? [String: Int] == ["count": 4, "avg": 25, "p95": 40, "max": 40])
    // Nearest rank: of twenty, the 19th.
    #expect(CIStats.p95((1...20).map(Double.init)) == 19)
    #expect(CIStats.rate(2, of: 3) == 66.7 && CIStats.rate(1, of: 0) == nil)
    #expect(CIStats.span("2026-12-16T13:00:00.500+03:00", "2026-12-16T10:00:10.500Z") == 10)
    #expect(CIStats.span("2026-12-16T10:00:10Z", "2026-12-16T10:00:00Z") == nil)
    let week = ToolPeriod(start: Date(timeIntervalSince1970: 7 * 86_400), end: Date(timeIntervalSince1970: 14 * 86_400))
    #expect(CIStats.previous(week) == ToolPeriod(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 7 * 86_400)))
}
