import Foundation
import MCP
import Synchronization

/// AI Studio's own GitHub Actions MCP server's tools, over GitHub's REST API (github.com, or GitHub Enterprise by
/// GITHUB_API_URL): how a branch, commit or pull request's workflow runs and checks stand, what failed in a period
/// grouped with the failed steps and log tails, flaky jobs, the slowest workflows and jobs, the success rate against
/// the period before, runs, releases with their tag's build, and a job's log. Pull request writes are opt-in. GitHub's own
/// hosted server lists runs one at a time; these sum a period up for the agent (the user, 2026-12-17: errors, slow
/// ones and status, each its own command, for a period).
public struct GitHubTools: Sendable {
    /// The REST API's root, ending in `/`: https://api.github.com/ or https://host/api/v3/.
    let api: URL
    let session: URLSession
    let trust: ServerTrust
    let credentials: Credentials
    let allowsApprovals: Bool
    let allowsWrites: Bool
    /// `owner/name` when no `repo` is given: GITHUB_REPOSITORY, or the project folder's remote on GitHub.
    let repository: String?

    typealias JSON = [String: Any]
    typealias Arguments = GitLabTools.Arguments

    /// `savedToken`: the token AI Studio keeps for GitHub, asked when GITHUB_TOKEN is missing or turned down;
    /// `gitPassword`: what git keeps for the host, after that. `session`: for tests, a stand-in for GitHub.
    public init(apiURL: String = "", token: String, repository: String? = nil, allowsApprovals: Bool = false, allowsWrites: Bool = false, trust: ServerTrust = ServerTrust(), session: URLSession? = nil,
                savedToken: (@Sendable () -> String?)? = nil, gitPassword: (@Sendable (String) -> String?)? = nil) {
        self.allowsApprovals = allowsApprovals || allowsWrites
        self.allowsWrites = allowsWrites
        api = Self.apiBase(apiURL)
        let host = Self.webHost(of: api)
        var sources: [@Sendable () -> Credentials.Way?] = []
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty { sources.append { Credentials.Way(token: token, label: "GITHUB_TOKEN") } }
        if let savedToken { sources.append { savedToken().map { Credentials.Way(token: $0, label: "AI Studio's GitHub token") } } }
        if let gitPassword { sources.append { gitPassword(host).map { Credentials.Way(token: $0, label: "git's sign-in for \(host)") } } }
        credentials = Credentials(sources)
        self.repository = repository.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.trimmingCharacters(in: .whitespaces) }
        self.trust = trust
        self.session = session ?? trust.session()
    }

    /// The API's root from what was set: empty or github.com is api.github.com; a GitHub Enterprise Server's own
    /// address gets `/api/v3`, where its REST API is.
    static func apiBase(_ text: String) -> URL {
        let fallback = URL(string: "https://api.github.com/")!
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { return fallback }
        if !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        guard var parts = URLComponents(string: address), let host = parts.host?.lowercased() else { return fallback }
        if host == "github.com" || host == "www.github.com" { return fallback }
        // GitHub Enterprise Cloud's own API host (api.acme.ghe.com) is the root, as api.github.com is.
        if !host.hasPrefix("api."), parts.path.isEmpty { parts.path = "/api/v3" }
        return URL(string: (parts.string ?? address) + "/") ?? fallback
    }

    /// Where the repositories are, as git remotes name them: github.com for api.github.com, the server's own host
    /// otherwise.
    static func webHost(of api: URL) -> String {
        let host = api.host()?.lowercased() ?? "github.com"
        if host == "api.github.com" { return "github.com" }
        return host.hasPrefix("api.") && host.hasSuffix(".ghe.com") ? String(host.dropFirst(4)) : host
    }

    static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    static let repo = string("owner/name, or the repository's URL; the project's GitHub repository when empty.")
    static let failures: Set<String> = ["failure", "timed_out", "startup_failure"]

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let week = ToolPeriod.schema(default: "the last 7 days")
        let filters: [String: Value] = [
            "repo": Self.repo, "branch": Self.string("Runs of one branch (or tag); every branch when empty."),
            "workflow": Self.string("One workflow: its name, file (ci.yml) or id."),
            "event": Self.string("Runs started by one event: push, pull_request, schedule, workflow_dispatch, release…"),
        ]
        func schema(_ properties: [String: Value], required: [String] = []) -> Value {
            KafkaTools.schema(properties.merging(filters) { a, _ in a }.merging(week) { a, _ in a }, required: required)
        }
        let limit = { (text: String) in Value.object(["type": "integer", "description": .string(text)]) }
        var tools = [
            Tool(
                name: "github_ci_status",
                description: "How a branch, tag, commit, pull request or one run stands: the latest run of each workflow on its commit with its conclusion, the failed jobs with their failed steps, other apps' checks and commit statuses, and a verdict. The default branch when nothing is given.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "ref": Self.string("A branch, tag or commit SHA; the default branch when empty."),
                    "pull_request": limit("A pull request's number, for its head commit."), "run_id": limit("One workflow run, by its id."),
                ]),
                annotations: read
            ),
            Tool(
                name: "github_ci_errors",
                description: "The CI errors of a period: failed workflow runs' failed jobs, grouped by workflow and job, with how often, the failed steps, the first and last time, the branches, and the tail of the latest one's log. A job that failed and also passed on the same commit, or passed when re-run, is marked flaky.",
                inputSchema: schema([
                    "limit": limit("How many groups, up to 50; 20 by default."),
                    "logs": limit("How many of the first groups get a log tail, 0 to 10; 3 by default."),
                    "lines": limit("The last so many lines of each log, 5 to 200; 30 by default."),
                    "runs": limit("How many failed runs, newest first, have their jobs read, up to 100; 30 by default."),
                ]),
                annotations: read
            ),
            Tool(
                name: "github_slow_jobs",
                description: "The slowest workflows and jobs of a period, slowest first: how many ran, their average, 95th percentile and longest duration, how long they waited to start, and the slowest one.",
                inputSchema: schema([
                    "limit": limit("How many workflows and jobs, up to 50; 10 by default."),
                    "runs": limit("How many runs, newest first, have their jobs read, up to 100; 30 by default."),
                ]),
                annotations: read
            ),
            Tool(
                name: "github_ci_stats",
                description: "How CI went in a period against the period of the same length before: runs by conclusion, the success rate, durations, per workflow and per branch.",
                inputSchema: schema(["limit": limit("How many workflows and branches, up to 50; 10 by default.")]),
                annotations: read
            ),
            Tool(
                name: "github_runs",
                description: "Workflow runs of a period, newest first: workflow, title, event, branch, commit, who started it, status, conclusion and duration.",
                inputSchema: schema([
                    "status": .object(["type": "string", "enum": ["queued", "in_progress", "completed", "success", "failure", "cancelled", "timed_out", "skipped", "action_required"]]),
                    "actor": Self.string("Runs started by one user's login."), "sha": Self.string("Runs of one commit, its whole SHA."),
                    "limit": limit("Up to 100; 30 by default."),
                ]),
                annotations: read
            ),
            Tool(
                name: "github_releases",
                description: "The repository's releases, newest first: tag, name, date, draft or pre-release, assets, and — to see whether the build of the tag passed — the latest run of each workflow on the tag.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "limit": limit("Up to 50; 10 by default."),
                    "builds": .object(["type": "boolean", "description": "The tag's workflow runs for the first 10; true by default."]),
                ]),
                annotations: read
            ),
            Tool(
                name: "github_job_log",
                description: "The end of a job's log, timestamps and colour codes removed; or only its lines matching grep.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "job_id": limit("The job's id, as the other tools give it."),
                    "lines": limit("The last so many lines, up to 2000; 200 by default."),
                    "grep": Self.string("Only the lines matching this regular expression, case ignored, with their line numbers."),
                ], required: ["job_id"]),
                annotations: read
            ),
        ]
        for (name, description) in [
            ("github_get_pull_request", "Read a pull request and its current head SHA, source and target branches."),
            ("github_pull_request_files", "Changed files with patches when available. Page through the results, and check the head SHA before approving."),
            ("github_pull_request_comments", "Read one page of discussion comments, inline comments and review decisions.")
        ] {
            tools.append(Tool(name: name, description: description,
                              inputSchema: KafkaTools.schema(["repo": Self.repo, "pull_request": limit("Pull request number."),
                                                             "page": limit("Page, starting at 1. Up to 30 entries per list.")],
                                                            required: ["pull_request"]), annotations: read))
        }
        if allowsWrites {
            tools.append(Tool(
                name: "github_merge_pull_request",
                description: "Merge a reviewed pull request at its exact head SHA from github_ci_status. Requires Contents write access.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "pull_request": limit("The pull request number."),
                    "sha": Self.string("Full SHA of the reviewed head commit."),
                    "merge_method": .object(["type": "string", "enum": ["merge", "squash", "rebase"]]),
                ], required: ["pull_request", "sha"]),
                annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
            ))
            tools.append(Tool(
                name: "github_create_pull_request",
                description: "Open a pull request from an existing branch. Returns its number and html_url. Does not push, approve or merge.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "title": Self.string("Pull request title."),
                    "head": Self.string("Source branch, or owner:branch for a fork."),
                    "base": Self.string("Target branch in the destination repository."),
                    "body": Self.string("Optional description in Markdown."),
                    "draft": .object(["type": "boolean", "description": "Open as a draft. Defaults to false."]),
                ], required: ["title", "head", "base"]),
                annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
            ))
        }
        if allowsApprovals {
            tools.append(Tool(
                name: "github_approve_pull_request",
                description: "Submit an APPROVE review without merging the pull request. Use the full head_sha from github_ci_status for the revision you reviewed.",
                inputSchema: KafkaTools.schema([
                    "repo": Self.repo, "pull_request": limit("The pull request number."),
                    "sha": Self.string("Full SHA of the reviewed head commit."),
                    "body": Self.string("Optional review message in Markdown."),
                ], required: ["pull_request", "sha"]),
                annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
            ))
        }
        return tools + ForgeAction.tools(gitLab: false, writes: allowsWrites)
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let text = try ToolOutput.text(try await answer(name, Arguments(arguments)))
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func answer(_ name: String, _ args: Arguments) async throws -> Any {
        if let action = ForgeAction.lookup(name, gitLab: false, writes: allowsWrites) {
            return try await perform(action, args)
        }
        return switch name {
        case "github_create_pull_request" where allowsWrites: try await createPullRequest(args)
        case "github_merge_pull_request" where allowsWrites: try await merge(args)
        case "github_approve_pull_request" where allowsApprovals: try await approve(args)
        case "github_get_pull_request", "github_pull_request_files", "github_pull_request_comments": try await pullRequest(name, args)
        case "github_ci_status": try await status(args)
        case "github_ci_errors": try await errors(args)
        case "github_slow_jobs": try await slow(args)
        case "github_ci_stats": try await stats(args)
        case "github_runs": try await listRuns(args)
        case "github_releases": try await releases(args)
        case "github_job_log": try await jobLog(args)
        default: throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    private func pullRequest(_ name: String, _ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        guard let number = args.integer("pull_request"), number > 0 else {
            throw KafkaTools.Problem("Give a positive pull_request number.")
        }
        let path = "repos/\(repo)/pulls/\(number)"
        let page = max(1, args.integer("page") ?? 1)
        let query = ["page": String(page), "per_page": "30"]
        let pull = try await object(path)
        let sha = (pull["head"] as? JSON)?["sha"] as? String ?? ""
        var result: JSON = ["number": number, "head_sha": sha, "page": page]
        if name == "github_get_pull_request" {
            result.merge(Self.picked(pull, ["title", "state", "body", "html_url", "draft", "merged", "mergeable", "changed_files", "additions", "deletions"])) { a, _ in a }
            for side in ["head", "base"] { result[side] = (pull[side] as? JSON)?["ref"] }
        } else if name == "github_pull_request_files" {
            let files = try await list(path + "/files", query)
            let after = try await object(path)
            guard !sha.isEmpty, (after["head"] as? JSON)?["sha"] as? String == sha else {
                throw KafkaTools.Problem("The pull request changed while loading files. Reload the current revision.")
            }
            result["files"] = files.map { Self.picked($0, ["filename", "previous_filename", "status", "additions", "deletions", "patch"]) }
        } else {
            for (key, endpoint) in [("discussion", "repos/\(repo)/issues/\(number)/comments"), ("inline", path + "/comments"), ("reviews", path + "/reviews")] {
                result[key] = try await list(endpoint, query).map { item in
                    var row = Self.picked(item, ["id", "state", "body", "path", "line", "commit_id", "html_url", "created_at", "submitted_at"])
                    row["author"] = (item["user"] as? JSON)?["login"]
                    return row
                }
            }
        }
        return result
    }

    func reviewedPullRequest(_ args: Arguments) throws -> (String, Int, String) {
        let repo = try repository(args)
        let value = args.values["pull_request"]
        guard let number = value?.intValue ?? value?.doubleValue.flatMap({ Int(exactly: $0) }), number > 0 else {
            throw KafkaTools.Problem("Give a positive pull_request number.")
        }
        guard let sha = args.text("sha")?.lowercased(), sha.count == 40, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw KafkaTools.Problem("Give the full reviewed head SHA from github_ci_status.")
        }
        return (repo, number, sha)
    }

    private func merge(_ args: Arguments) async throws -> JSON {
        let (repo, number, sha) = try reviewedPullRequest(args)
        var body = ["sha": sha]
        if args.values["merge_method"] != nil {
            guard let method = args.text("merge_method"), ["merge", "squash", "rebase"].contains(method) else {
                throw KafkaTools.Problem("Choose merge, squash or rebase.")
            }
            body["merge_method"] = method
        }
        guard let account = credentials.current() else {
            throw KafkaTools.Problem("Sign in with a GitHub token with Contents write access.")
        }
        let (data, _) = try await send("repos/\(repo)/pulls/\(number)/merge", account: account,
                                       payload: JSONEncoder().encode(body), method: "PUT")
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? JSON,
              reply["merged"] as? Bool == true, let commit = reply["sha"] as? String, !commit.isEmpty else {
            throw KafkaTools.Problem("GitHub did not confirm the merge. Check the pull request before retrying.")
        }
        return ["repo": repo, "pull_request": number, "merged": true, "sha": commit]
    }

    /// GitHub accepts reviews of older commits. Check the head first and bind the review to the
    /// requested commit so a concurrent push cannot move the approval to an unreviewed revision.
    private func approve(_ args: Arguments) async throws -> JSON {
        let (repo, number, sha) = try reviewedPullRequest(args)
        guard let reviewer = credentials.current() else {
            throw KafkaTools.Problem("Sign in with a GitHub token with Pull requests write access.")
        }
        let path = "repos/\(repo)/pulls/\(number)"
        let (data, _) = try await send(path, account: reviewer)
        let pull = try JSONSerialization.jsonObject(with: data) as? JSON
        guard pull?["state"] as? String == "open" else { throw KafkaTools.Problem("The pull request is not open.") }
        guard (pull?["head"] as? JSON)?["sha"] as? String == sha else {
            throw KafkaTools.Problem("The pull request head changed. Review the current diff and head SHA before approving.")
        }
        var body = ["event": "APPROVE", "commit_id": sha]
        body["body"] = args.text("body")
        let (reply, _) = try await send(path + "/reviews", account: reviewer, payload: JSONEncoder().encode(body))
        guard let review = try JSONSerialization.jsonObject(with: reply) as? JSON,
              review["state"] as? String == "APPROVED", review["commit_id"] as? String == sha else {
            throw KafkaTools.Problem("Could not confirm the approval. Check the pull request before retrying.")
        }
        var result = Self.picked(review, ["id", "state", "commit_id", "html_url", "submitted_at"])
        result["reviewer"] = (review["user"] as? JSON)?["login"]
        result["pull_request"] = number
        result["repo"] = repo
        return result
    }

    // MARK: - Status

    private func status(_ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        if let id = args.integer("run_id") {
            let run = try await object("repos/\(repo)/actions/runs/\(id)")
            var shown = Self.run(run)
            let jobs = try await jobs(repo, run: id)
            var counts: [String: Int] = [:]
            for job in jobs { counts[job["conclusion"] as? String ?? job["status"] as? String ?? "unknown", default: 0] += 1 }
            shown["jobs"] = counts
            let failed = jobs.filter { Self.failures.contains($0["conclusion"] as? String ?? "") }
            if !failed.isEmpty { shown["failed_jobs"] = failed.map(Self.job) }
            return shown
        }
        var answer: JSON = [:]
        let sha: String
        if let number = args.integer("pull_request") {
            let pull = try await object("repos/\(repo)/pulls/\(number)")
            let head = pull["head"] as? JSON
            guard let headSHA = head?["sha"] as? String else { throw KafkaTools.Problem("Pull request \(number) has no head commit.") }
            sha = headSHA
            answer["pull_request"] = number
            answer["head_sha"] = headSHA
            answer["branch"] = head?["ref"]
            answer["state"] = pull["state"]
        } else {
            let ref = try await ref(args, repo)
            guard let found = try await object("repos/\(repo)/commits/\(GitLabTools.segment(ref))")["sha"] as? String else {
                throw KafkaTools.Problem("GitHub has no commit for \(ref).")
            }
            sha = found
            answer["ref"] = ref
        }
        answer["sha"] = String(sha.prefix(7))

        // The newest run of each workflow on the commit: a re-run or a later push of the same commit replaces the earlier.
        let runs = try await object("repos/\(repo)/actions/runs", ["head_sha": sha, "per_page": "100"])["workflow_runs"] as? [JSON] ?? []
        var latest: [String: JSON] = [:]
        for run in runs {
            let key = "\(run["workflow_id"] ?? run["name"] ?? "")"
            if (run["id"] as? Int ?? 0) > (latest[key]?["id"] as? Int ?? -1) { latest[key] = run }
        }
        var shown: [JSON] = []
        var failedLeft = 5
        for run in latest.values.sorted(by: { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }) {
            var line = Self.run(run)
            line.removeValue(forKey: "head_sha")
            if Self.failures.contains(run["conclusion"] as? String ?? ""), failedLeft > 0, let id = run["id"] as? Int {
                failedLeft -= 1
                line["failed_jobs"] = try await jobs(repo, run: id).filter { Self.failures.contains($0["conclusion"] as? String ?? "") }.map(Self.job)
            }
            shown.append(line)
        }
        answer["workflow_runs"] = shown

        // Checks of other apps (and of Actions' jobs), and commit statuses of CI that reports the old way.
        var states: [String] = latest.values.map { $0["conclusion"] as? String ?? $0["status"] as? String ?? "" }
        if let checks = try? await object("repos/\(repo)/commits/\(sha)/check-runs", ["per_page": "100"])["check_runs"] as? [JSON], !checks.isEmpty {
            var counts: [String: Int] = [:]
            for check in checks {
                let state = check["conclusion"] as? String ?? check["status"] as? String ?? "unknown"
                counts[state, default: 0] += 1
                states.append(state)
            }
            answer["checks"] = counts
            let others = checks.filter { check in
                (check["app"] as? JSON)?["slug"] as? String != "github-actions"
                    && (Self.failures.contains(check["conclusion"] as? String ?? "") || check["conclusion"] as? String == "action_required")
            }
            if !others.isEmpty {
                answer["failing_checks"] = others.map { check -> JSON in
                    var entry = Self.picked(check, ["name", "conclusion", "html_url"])
                    entry["app"] = (check["app"] as? JSON)?["slug"]
                    entry["title"] = (check["output"] as? JSON)?["title"]
                    return GitLabTools.compact(entry)
                }
            }
        }
        if let combined = try? await object("repos/\(repo)/commits/\(sha)/status"), (combined["total_count"] as? Int ?? 0) > 0 {
            var statuses: JSON = ["state": combined["state"] ?? NSNull()]
            let failing = (combined["statuses"] as? [JSON] ?? []).filter { ["failure", "error"].contains($0["state"] as? String ?? "") }
            if !failing.isEmpty { statuses["failing"] = failing.map { Self.picked($0, ["context", "state", "description", "target_url"]) } }
            answer["statuses"] = statuses
            states.append(combined["state"] as? String ?? "")
        }
        answer["verdict"] = Self.verdict(states)
        return answer
    }

    /// One word for the agent: failing when anything failed, running while anything runs, passing when something passed.
    static func verdict(_ states: [String]) -> String {
        if states.contains(where: { failures.contains($0) || ["error", "action_required"].contains($0) }) { return "failing" }
        if states.contains(where: { ["queued", "in_progress", "pending", "waiting", "requested"].contains($0) }) { return "running" }
        if states.contains("success") { return "passing" }
        return states.isEmpty ? "nothing ran" : "neither passed nor failed"
    }

    // MARK: - Errors

    private func errors(_ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        let period = try ToolPeriod.parse(args.values, default: GitLabTools.ciPeriod)
        let lines = min(200, max(5, args.integer("lines") ?? 30))
        var logsLeft = min(10, max(0, args.integer("logs") ?? 3))
        let found = try await runs(repo, args, period: period, query: ["status": "completed"])
        var answer: JSON = ["repo": repo, "period": period.json, "runs": found.runs.count]
        let failed = found.runs.filter { Self.failures.contains($0["conclusion"] as? String ?? "") }
        answer["failed_runs"] = failed.count
        // A workflow that failed and passed on the same commit failed by chance — a flaky test, a runner — not because of the code.
        let passedOn = Set(found.runs.filter { $0["conclusion"] as? String == "success" }.map { "\($0["workflow_id"] ?? "")|\($0["head_sha"] ?? "")" })

        struct Failure {
            let job: JSON
            let run: JSON
            let flaky: Bool
        }
        var groups: [String: [Failure]] = [:]
        var order: [String] = []
        func add(_ job: JSON, _ run: JSON, flaky: Bool) {
            let key = "\(run["name"] as? String ?? "")|\(job["name"] as? String ?? "")"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(Failure(job: job, run: run, flaky: flaky))
        }
        let toRead = min(100, max(1, args.integer("runs") ?? 30))
        for run in failed.prefix(toRead) {
            guard let id = run["id"] as? Int else { continue }
            let flaky = passedOn.contains("\(run["workflow_id"] ?? "")|\(run["head_sha"] ?? "")")
            let failedJobs = try await jobs(repo, run: id).filter { Self.failures.contains($0["conclusion"] as? String ?? "") }
            // A workflow that never started — a broken file, a missing secret for a reusable one — has no job to blame.
            if failedJobs.isEmpty {
                add(["name": "(\(run["conclusion"] as? String ?? "failed") — no job failed)", "conclusion": run["conclusion"] ?? NSNull(),
                     "completed_at": run["updated_at"] ?? NSNull(), "html_url": run["html_url"] ?? NSNull()], run, flaky: flaky)
            }
            for job in failedJobs { add(job, run, flaky: flaky) }
        }
        // A run that passed on a later attempt: what failed in the attempt before is flaky too. The run's list shows
        // only its last attempt, so a few of them are asked for the one before.
        for run in found.runs.filter({ $0["conclusion"] as? String == "success" && ($0["run_attempt"] as? Int ?? 1) > 1 }).prefix(5) {
            guard let id = run["id"] as? Int, let attempt = run["run_attempt"] as? Int,
                  let earlier = try? await jobs(repo, run: id, attempt: attempt - 1) else { continue }
            for job in earlier where Self.failures.contains(job["conclusion"] as? String ?? "") { add(job, run, flaky: true) }
        }

        let sorted = order.compactMap { groups[$0] }.sorted { $0.count > $1.count }
        var shown: [JSON] = []
        for group in sorted.prefix(args.limit(default: 20, max: 50)) {
            let newest = group.max { (CIStats.date($0.job["completed_at"]) ?? .distantPast) < (CIStats.date($1.job["completed_at"]) ?? .distantPast) } ?? group[0]
            var entry: JSON = ["workflow": newest.run["name"] ?? NSNull(), "job": newest.job["name"] ?? NSNull(), "count": group.count]
            let times = group.compactMap { CIStats.date($0.job["completed_at"]) }
            if let first = times.min() { entry["first"] = ToolPeriod.iso(first) }
            if let last = times.max() { entry["last"] = ToolPeriod.iso(last) }
            var steps: [String: Int] = [:]
            var conclusions: [String: Int] = [:]
            var branches: [String] = []
            for failure in group {
                for step in Self.failedSteps(failure.job) { steps[step, default: 0] += 1 }
                conclusions[failure.job["conclusion"] as? String ?? "failure", default: 0] += 1
                if let branch = failure.run["head_branch"] as? String, !branches.contains(branch) { branches.append(branch) }
            }
            if !steps.isEmpty { entry["failed_steps"] = steps }
            if conclusions.keys.contains(where: { $0 != "failure" }) { entry["conclusions"] = conclusions }
            entry["branches"] = Array(branches.prefix(5))
            let flaky = group.filter(\.flaky).count
            if flaky > 0 {
                entry["flaky"] = true
                entry["flaky_failures"] = flaky
            }
            var latest: JSON = ["run_id": newest.run["id"] ?? NSNull(), "url": newest.job["html_url"] ?? newest.run["html_url"] ?? NSNull()]
            if let job = newest.job["id"] { latest["job_id"] = job }
            if let sha = newest.run["head_sha"] as? String { latest["sha"] = String(sha.prefix(7)) }
            if let attempt = newest.job["run_attempt"] ?? newest.run["run_attempt"] { latest["attempt"] = attempt }
            entry["latest"] = latest
            if logsLeft > 0, let id = newest.job["id"] as? Int {
                logsLeft -= 1
                do {
                    entry["log_tail"] = GitLabTools.tail(Self.untilFailure(try await log(repo, job: id, bytes: GitLabTools.logBytes)), lines: lines)
                } catch {
                    entry["log_tail"] = "Log not read: \(error.localizedDescription)"
                }
            }
            shown.append(entry)
        }
        answer["groups"] = shown
        if sorted.count > shown.count { answer["more_groups"] = sorted.count - shown.count }
        var notes: [String] = []
        if failed.count > toRead { notes.append("The jobs of the newest \(toRead) of \(failed.count) failed runs were read; give runs for more.") }
        if found.capped { notes.append("Only the newest \(found.runs.count) runs of the period were read; give a shorter period for the rest.") }
        if failed.isEmpty, shown.isEmpty { notes.append("No workflow run failed in the period.") }
        if !notes.isEmpty { answer["note"] = notes.joined(separator: " ") }
        return answer
    }

    // MARK: - Slow

    private func slow(_ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        let period = try ToolPeriod.parse(args.values, default: GitLabTools.ciPeriod)
        let limit = args.limit(default: 10, max: 50)
        let found = try await runs(repo, args, period: period, query: ["status": "completed"])
        let finished = found.runs.filter { ["success", "failure", "timed_out"].contains($0["conclusion"] as? String ?? "") }
        var answer: JSON = ["repo": repo, "period": period.json, "runs": finished.count]

        var workflows: [String: [JSON]] = [:]
        for run in finished { workflows[run["name"] as? String ?? "", default: []].append(run) }
        answer["workflows"] = Self.ranked(workflows, limit: limit, duration: { CIStats.span($0["run_started_at"], $0["updated_at"]) }) { name, runs, slowest, seconds in
            var example = Self.picked(slowest, ["id", "head_branch", "html_url"])
            example["seconds"] = CIStats.seconds(seconds)
            return ["workflow": name, "count": runs.count,
                    "duration_s": CIStats.summary(runs.compactMap { CIStats.span($0["run_started_at"], $0["updated_at"]) }),
                    "queued_s": CIStats.summary(runs.compactMap { CIStats.span($0["created_at"], $0["run_started_at"]) }),
                    "slowest": example]
        }

        // Jobs come a run at a time: those of the newest runs only.
        let sample = min(100, max(1, args.integer("runs") ?? 30))
        var jobs: [String: [JSON]] = [:]
        for run in finished.prefix(sample) {
            guard let id = run["id"] as? Int else { continue }
            for job in try await self.jobs(repo, run: id) where job["conclusion"] as? String != "skipped" {
                var job = job
                job["workflow_name"] = run["name"]
                job["head_branch"] = run["head_branch"]
                jobs["\(run["name"] as? String ?? "")|\(job["name"] as? String ?? "")", default: []].append(job)
            }
        }
        answer["jobs_from_runs"] = min(sample, finished.count)
        answer["slowest_jobs"] = Self.ranked(jobs, limit: limit, duration: { CIStats.span($0["started_at"], $0["completed_at"]) }) { _, jobs, slowest, seconds in
            var example = Self.picked(slowest, ["id", "conclusion", "head_branch", "html_url"])
            example["seconds"] = CIStats.seconds(seconds)
            return ["workflow": slowest["workflow_name"] ?? NSNull(), "job": slowest["name"] ?? NSNull(), "count": jobs.count,
                    "duration_s": CIStats.summary(jobs.compactMap { CIStats.span($0["started_at"], $0["completed_at"]) }),
                    "queued_s": CIStats.summary(jobs.compactMap { CIStats.span($0["created_at"], $0["started_at"]) }),
                    "slowest": example]
        }
        if found.capped { answer["note"] = "Only the newest \(found.runs.count) runs of the period were read; give a shorter period for the rest." }
        return answer
    }

    /// Groups slowest first by their 95th percentile, each shaped by `shape` with its slowest member.
    static func ranked(_ groups: [String: [JSON]], limit: Int, duration: (JSON) -> Double?,
                       shape: (String, [JSON], JSON, Double) -> JSON) -> [JSON] {
        groups.compactMap { name, members -> (Int, String, JSON)? in
            let timed = members.compactMap { member in duration(member).map { (member, $0) } }
            guard let slowest = timed.max(by: { $0.1 < $1.1 }) else { return nil }
            return (CIStats.p95(timed.map(\.1)), name, shape(name, timed.map(\.0), slowest.0, slowest.1))
        }
        .sorted { ($0.0, $1.1) > ($1.0, $0.1) }
        .prefix(limit).map(\.2)
    }

    // MARK: - Stats

    private func stats(_ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        let period = try ToolPeriod.parse(args.values, default: GitLabTools.ciPeriod)
        let before = CIStats.previous(period)
        let limit = args.limit(default: 10, max: 50)
        let now = try await runs(repo, args, period: period, query: [:])
        let then = try await runs(repo, args, period: before, query: [:])
        var answer: JSON = ["repo": repo, "period": period.json]
        let current = Self.runStats(now.runs)
        answer.merge(current) { _, new in new }
        func split(_ key: String, _ label: String) -> [JSON] {
            var groups: [String: [JSON]] = [:]
            for run in now.runs { groups[run[key] as? String ?? "", default: []].append(run) }
            return groups.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }.prefix(limit).map { name, runs in
                var entry = Self.runStats(runs)
                entry.removeValue(forKey: "by_conclusion")
                entry[label] = name
                entry["failed"] = runs.filter { Self.failures.contains($0["conclusion"] as? String ?? "") }.count
                return entry
            }
        }
        if args.text("workflow") == nil { answer["by_workflow"] = split("name", "workflow") }
        if args.text("branch") == nil { answer["by_branch"] = split("head_branch", "branch") }
        let previous = Self.runStats(then.runs)
        answer["previous"] = previous.merging(["period": before.json]) { _, new in new }
        var change: JSON = ["runs": now.runs.count - then.runs.count]
        if let rate = CIStats.change(current["success_rate"] as? Double, previous["success_rate"] as? Double) { change["success_rate"] = rate }
        if let p95 = CIStats.change(((current["duration_s"] as? JSON)?["p95"] as? Int).map(Double.init),
                                    ((previous["duration_s"] as? JSON)?["p95"] as? Int).map(Double.init)) { change["p95_s"] = p95 }
        answer["change"] = change
        if now.capped || then.capped { answer["note"] = "Only the newest thousand runs of a period were read." }
        return answer
    }

    /// Runs counted by conclusion (or status, while they run), the success rate of those that passed or failed, and
    /// how long the finished ones took.
    static func runStats(_ runs: [JSON]) -> JSON {
        var counts: [String: Int] = [:]
        for run in runs { counts[run["conclusion"] as? String ?? run["status"] as? String ?? "unknown", default: 0] += 1 }
        let failed = failures.reduce(0) { $0 + (counts[$1] ?? 0) }
        var stats: JSON = ["runs": runs.count, "by_conclusion": counts]
        stats["success_rate"] = CIStats.rate(counts["success"] ?? 0, of: (counts["success"] ?? 0) + failed) ?? NSNull()
        stats["duration_s"] = CIStats.summary(runs.compactMap { run -> Double? in
            guard ["success", "failure", "timed_out"].contains(run["conclusion"] as? String ?? "") else { return nil }
            return CIStats.span(run["run_started_at"], run["updated_at"])
        })
        return stats
    }

    // MARK: - Runs, releases, logs

    private func listRuns(_ args: Arguments) async throws -> JSON {
        let repo = try repository(args)
        let period = try ToolPeriod.parse(args.values, default: GitLabTools.ciPeriod)
        var query: [String: String] = [:]
        if let status = args.text("status") { query["status"] = status }
        if let actor = args.text("actor") { query["actor"] = actor }
        if let sha = args.text("sha") { query["head_sha"] = sha }
        let found = try await runs(repo, args, period: period, query: query, limit: args.limit(default: 30, max: 100))
        return ["repo": repo, "period": period.json, "total_count": found.total, "runs": found.runs.map(Self.run)]
    }

    private func releases(_ args: Arguments) async throws -> [JSON] {
        let repo = try repository(args)
        let list = try await self.list("repos/\(repo)/releases", ["per_page": String(args.limit(default: 10, max: 50))])
        let builds = args.flag("builds", default: true)
        var shown: [JSON] = []
        for (index, release) in list.enumerated() {
            var entry = Self.picked(release, ["tag_name", "name", "published_at", "html_url"])
            if release["draft"] as? Bool == true { entry["draft"] = true }
            if release["prerelease"] as? Bool == true { entry["prerelease"] = true }
            entry["author"] = (release["author"] as? JSON)?["login"]
            entry["assets"] = (release["assets"] as? [Any])?.count ?? 0
            // A tag's push runs with the tag as its branch.
            if builds, index < 10, let tag = release["tag_name"] as? String {
                do {
                    let runs = try await object("repos/\(repo)/actions/runs", ["branch": tag, "per_page": "20"])["workflow_runs"] as? [JSON] ?? []
                    var latest: [String: JSON] = [:]
                    for run in runs where latest[run["name"] as? String ?? ""] == nil { latest[run["name"] as? String ?? ""] = run }
                    entry["builds"] = latest.isEmpty ? "No workflow ran for the tag." as Any
                        : latest.values.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
                            .map { Self.picked($0, ["name", "status", "conclusion", "html_url"]) }
                } catch {
                    entry["builds"] = "Not read: \(error.localizedDescription)"
                }
            }
            shown.append(entry)
        }
        return shown
    }

    private func jobLog(_ args: Arguments) async throws -> String {
        let repo = try repository(args)
        let id = try args.number("job_id")
        let lines = min(2000, max(1, args.integer("lines") ?? 200))
        let text = try await log(repo, job: id, bytes: Self.wholeLogBytes)
        guard let pattern = args.text("grep") else { return GitLabTools.tail(text, lines: lines) }
        let expression = (try? Regex(pattern).ignoresCase()) ?? (try? Regex(NSRegularExpression.escapedPattern(for: pattern)).ignoresCase())
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        var matching: [String] = []
        for (index, line) in all.enumerated() {
            let found = expression.map { line.contains($0) } ?? line.localizedCaseInsensitiveContains(pattern)
            if found { matching.append("\(index + 1): " + (line.count > 300 ? String(line.prefix(300)) + "…" : String(line))) }
        }
        if matching.isEmpty { return "No line of the job's log matches \(pattern)." }
        let head = matching.count > lines ? ["… \(matching.count - lines) earlier matching lines"] : []
        return (head + matching.suffix(lines)).joined(separator: "\n")
    }

    /// How much of a log's end github_job_log reads: enough for its 2000 lines and grep through most of a job.
    static let wholeLogBytes = 1024 * 1024

    /// The end of a job's log as text: GitHub answers with a redirect to a signed address in its storage, read
    /// without GitHub's token and only from where the end starts.
    func log(_ repo: String, job: Int, bytes: Int) async throws -> String {
        let (data, response) = try await send("repos/\(repo)/actions/jobs/\(job)/logs", following: false)
        var body = data
        if (300..<400).contains(response.statusCode) {
            guard let location = response.value(forHTTPHeaderField: "Location"), let url = URL(string: location, relativeTo: api)?.absoluteURL else {
                throw KafkaTools.Problem("GitHub didn't say where the job's log is.")
            }
            var request = URLRequest(url: url)
            request.setValue("bytes=-\(bytes)", forHTTPHeaderField: "Range")
            // Only GitHub itself gets the token: the storage's address carries its own signature.
            if url.host()?.lowercased() == api.host()?.lowercased(), let way = credentials.current() {
                request.setValue("Bearer " + way.token, forHTTPHeaderField: "Authorization")
            }
            var (stored, answer) = try await fetch(request, following: true)
            if answer.statusCode == 416 {
                request.setValue(nil, forHTTPHeaderField: "Range")
                (stored, answer) = try await fetch(request, following: true)
            }
            guard (200..<300).contains(answer.statusCode) else { throw KafkaTools.Problem("The job's log couldn't be read: its storage answered \(answer.statusCode).") }
            body = stored
        }
        return Self.plainLog(String(decoding: body.suffix(bytes), as: UTF8.self))
    }

    /// A job's log without the timestamp GitHub puts before each line, its colours and its group markers.
    static func plainLog(_ log: String) -> String {
        var text = GitLabTools.plain(log)
        text = text.replacingOccurrences(of: "(?m)^\u{FEFF}?\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?Z ?", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?m)^##\\[endgroup\\]\\n?", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?m)^##\\[group\\]", with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "(?m)^##\\[(error|warning|notice)\\]", with: "$1: ", options: .regularExpression)
    }

    /// A failed job's log up to its last error: what follows is the runner's cleaning up (post-job steps, git config,
    /// orphan processes), which would fill a short tail in place of why the job failed.
    static func untilFailure(_ log: String) -> String {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        guard let last = lines.lastIndex(where: { $0.hasPrefix("error: ") }) else { return log }
        return lines[...last].joined(separator: "\n")
    }

    // MARK: - Pieces

    private func createPullRequest(_ args: Arguments) async throws -> JSON {
        if args.values["repo"] != nil, args.text("repo") == nil { throw KafkaTools.Problem("Give repo as owner/name.") }
        let repo = try repository(args)
        guard let title = args.text("title"), let head = args.text("head"), let base = args.text("base") else {
            throw KafkaTools.Problem("Give title, head and base.")
        }
        guard head != base else { throw KafkaTools.Problem("Choose different head and base branches.") }
        var body: JSON = ["title": title, "head": head, "base": base]
        if let value = args.values["body"] {
            guard case .string(let markdown) = value else { throw KafkaTools.Problem("Give body as text.") }
            body["body"] = markdown
        }
        if let value = args.values["draft"] {
            guard case .bool(let draft) = value else { throw KafkaTools.Problem("Give draft as a boolean.") }
            body["draft"] = draft
        }
        guard let author = credentials.current() else {
            throw KafkaTools.Problem("Sign in with a GitHub token with Pull requests write access.")
        }
        let (data, _) = try await send("repos/\(repo)/pulls", account: author, payload: JSONSerialization.data(withJSONObject: body))
        guard let pull = try? JSONSerialization.jsonObject(with: data) as? JSON,
              let number = pull["number"] as? Int, number > 0,
              let url = pull["html_url"] as? String, !url.isEmpty else {
            throw KafkaTools.Problem("Could not confirm creation. Check existing pull requests before retrying.")
        }
        return Self.picked(pull, ["number", "html_url", "title", "state", "draft"])
    }

    /// `owner/name` from `repo`, a URL of it, or the repository the server was started for.
    func repository(_ args: Arguments) throws -> String {
        guard let given = args.text("repo") ?? repository else {
            throw KafkaTools.Problem("Give repo as owner/name: the project's folder has no remote on \(Self.webHost(of: api)).")
        }
        let name = given.contains("://") || given.hasPrefix("git@") ? GitSignIn.repository(ofRemote: given) ?? given : given
        let parts = name.split(separator: "/")
        guard parts.count == 2, !parts.contains("."), !parts.contains("..") else { throw KafkaTools.Problem("Give repo as owner/name, such as octo-org/app; \(given) isn't one.") }
        return parts.map { GitLabTools.segment(String($0)) }.joined(separator: "/")
    }

    /// The ref asked for, or the repository's default branch.
    private func ref(_ args: Arguments, _ repo: String) async throws -> String {
        if let ref = args.text("ref") { return ref }
        guard let branch = try await object("repos/\(repo)")["default_branch"] as? String, !branch.isEmpty else {
            throw KafkaTools.Problem("The repository has no default branch; give ref.")
        }
        return branch
    }

    /// The workflow's id or file as the API takes it in a path: a name is looked up among the repository's.
    private func workflow(_ given: String, in repo: String) async throws -> String {
        if Int(given) != nil { return given }
        let file = given.split(separator: "/").last.map(String.init) ?? given
        if file.hasSuffix(".yml") || file.hasSuffix(".yaml") { return GitLabTools.segment(file) }
        let workflows = try await object("repos/\(repo)/actions/workflows", ["per_page": "100"])["workflows"] as? [JSON] ?? []
        if let match = workflows.first(where: { ($0["name"] as? String)?.lowercased() == given.lowercased() }), let id = match["id"] as? Int {
            return String(id)
        }
        let names = workflows.compactMap { $0["name"] as? String }
        throw KafkaTools.Problem("The repository has no workflow \(given)\(names.isEmpty ? "" : "; it has " + names.joined(separator: ", ")).")
    }

    /// The runs created in the period with the call's filters — branch, workflow, event — newest first, a hundred a
    /// page, up to `limit` (GitHub finds at most a thousand for a filtered list); `capped` when there were more.
    func runs(_ repo: String, _ args: Arguments, period: ToolPeriod, query: [String: String], limit: Int = 1000) async throws -> (runs: [JSON], total: Int, capped: Bool) {
        var query = query
        query["created"] = ToolPeriod.iso(period.start) + ".." + ToolPeriod.iso(period.end)
        if let branch = args.text("branch") { query["branch"] = branch }
        if let event = args.text("event") { query["event"] = event }
        var path = "repos/\(repo)/actions/runs"
        if let given = args.text("workflow") { path = "repos/\(repo)/actions/workflows/\(try await workflow(given, in: repo))/runs" }
        let size = min(100, limit)
        var found: [JSON] = []
        var total = 0
        for page in 1...10 {
            let answer = try await object(path, query.merging(["per_page": String(size), "page": String(page)]) { _, new in new })
            let part = answer["workflow_runs"] as? [JSON] ?? []
            total = answer["total_count"] as? Int ?? total
            found += part
            if part.count < size || found.count >= total || found.count >= limit { break }
        }
        return (Array(found.prefix(limit)), max(total, found.count), found.count < total && limit >= 1000)
    }

    /// A run's jobs — of its last attempt, or of `attempt`.
    func jobs(_ repo: String, run: Int, attempt: Int? = nil) async throws -> [JSON] {
        let path = attempt.map { "repos/\(repo)/actions/runs/\(run)/attempts/\($0)/jobs" } ?? "repos/\(repo)/actions/runs/\(run)/jobs"
        return try await object(path, ["per_page": "100"])["jobs"] as? [JSON] ?? []
    }

    static func picked(_ object: JSON, _ keys: [String]) -> JSON {
        var picked: JSON = [:]
        for key in keys { if let value = object[key], !(value is NSNull) { picked[key] = value } }
        return picked
    }

    static func run(_ run: JSON) -> JSON {
        var shown = picked(run, ["id", "name", "display_title", "event", "status", "conclusion", "head_branch", "run_number", "created_at", "html_url"])
        if let sha = run["head_sha"] as? String { shown["head_sha"] = String(sha.prefix(7)) }
        if let attempt = run["run_attempt"] as? Int, attempt > 1 { shown["run_attempt"] = attempt }
        if let actor = (run["triggering_actor"] as? JSON ?? run["actor"] as? JSON)?["login"] { shown["actor"] = actor }
        if run["status"] as? String == "completed", let seconds = CIStats.span(run["run_started_at"], run["updated_at"]) { shown["duration_s"] = CIStats.seconds(seconds) }
        return shown
    }

    static func job(_ job: JSON) -> JSON {
        var shown = picked(job, ["id", "name", "conclusion", "completed_at", "html_url", "runner_name"])
        if let seconds = CIStats.span(job["started_at"], job["completed_at"]) { shown["duration_s"] = CIStats.seconds(seconds) }
        let steps = failedSteps(job)
        if !steps.isEmpty { shown["failed_steps"] = steps }
        return shown
    }

    static func failedSteps(_ job: JSON) -> [String] {
        (job["steps"] as? [JSON] ?? []).filter { failures.contains($0["conclusion"] as? String ?? "") }.compactMap { $0["name"] as? String }
    }

    // MARK: - REST

    func object(_ path: String, _ query: [String: String] = [:]) async throws -> JSON {
        let (data, _) = try await send(path, query: query)
        guard let object = try JSONSerialization.jsonObject(with: data) as? JSON else { throw KafkaTools.Problem("GitHub's answer to \(path) isn't an object.") }
        return object
    }

    func list(_ path: String, _ query: [String: String] = [:]) async throws -> [JSON] {
        let (data, _) = try await send(path, query: query)
        guard let list = try JSONSerialization.jsonObject(with: data) as? [JSON] else { throw KafkaTools.Problem("GitHub's answer to \(path) isn't a list.") }
        return list
    }

    /// Reads can fall back to another token. Writes and approval checks stay on one account and reject redirects.
    func send(_ path: String, query: [String: String] = [:], following: Bool = true,
              account: Credentials.Way? = nil, payload: Data? = nil, method: String = "POST") async throws -> (Data, HTTPURLResponse) {
        let root = path == "graphql" && api.path.hasSuffix("/v3") ? api.deletingLastPathComponent() : api
        guard var components = URLComponents(string: root.absoluteString + path) else { throw KafkaTools.Problem("Bad path \(path).") }
        if !query.isEmpty { components.percentEncodedQuery = GitLabTools.query(query) }
        guard let url = components.url else { throw KafkaTools.Problem("Bad path \(path).") }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        if let payload {
            guard account != nil else { throw KafkaTools.Problem("A GitHub write requires a signed-in account.") }
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
        }
        while true {
            let way = account ?? credentials.current()
            request.setValue(way.map { "Bearer " + $0.token }, forHTTPHeaderField: "Authorization")
            let (data, response) = try await fetch(request, following: following && account == nil)
            if account != nil {
                if response.statusCode == 401 || response.statusCode == 403 && response.value(forHTTPHeaderField: "x-ratelimit-remaining") != "0" {
                    let permission: String
                    if path.contains("/actions/runs/") { permission = "Actions write access" }
                    else if path.contains("/git/") || path.hasSuffix("/releases") || path.hasSuffix("/merge") { permission = "Contents write access" }
                    else if path == "graphql" { permission = "GraphQL permissions for this repository" }
                    else { permission = "Pull requests write access" }
                    throw KafkaTools.Problem("GitHub refused the request (\(response.statusCode)). Check the signed-in account’s \(permission).")
                }
                guard (200..<300).contains(response.statusCode) else { throw problem(response, data, path: path, signedIn: true) }
                return (data, response)
            }
            // Turned down: the next token, if there is one.
            if response.statusCode == 401, let way {
                credentials.refused(way)
                if credentials.current() != nil { continue }
            }
            guard (200..<400).contains(response.statusCode) else { throw problem(response, data, path: path, signedIn: way != nil) }
            return (data, response)
        }
    }

    func fetch(_ request: URLRequest, following: Bool) async throws -> (Data, HTTPURLResponse) {
        let data: Data, response: URLResponse
        do {
            (data, response) = following ? try await ServerTrust.data(for: request, in: session) : try await session.data(for: request, delegate: StayPut())
        } catch {
            if let why = trust.explain(error, host: request.url?.host() ?? "GitHub", prefix: "GITHUB") { throw KafkaTools.Problem(why) }
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw KafkaTools.Problem("GitHub's answer isn't HTTP.") }
        return (data, http)
    }

    /// What GitHub turned down, and what to do: a spent rate limit says when it resets.
    func problem(_ response: HTTPURLResponse, _ data: Data, path: String, signedIn: Bool, now: Date = .now) -> KafkaTools.Problem {
        let message = ((try? JSONSerialization.jsonObject(with: data)) as? JSON)?["message"] as? String
        let detail = message.map { " (\($0))" } ?? ""
        let host = Self.webHost(of: api)
        let tokens = host == "github.com" ? "https://github.com/settings/personal-access-tokens" : "https://\(host)/settings/tokens"
        switch response.statusCode {
        case 401:
            let tried = credentials.tried
            return KafkaTools.Problem((tried.isEmpty ? "GitHub wants a token for this" : "GitHub didn't accept " + tried.joined(separator: " nor ")) + detail
                + ". Set GITHUB_TOKEN in the server's settings — a fine-grained token with Actions and Contents read, made at \(tokens) — or add a GitHub token in AI Studio's Settings.")
        case 403, 429:
            if response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" {
                var text = "GitHub's rate limit is spent"
                if let limit = response.value(forHTTPHeaderField: "x-ratelimit-limit") { text += ": \(limit) requests an hour" }
                if let reset = response.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init) {
                    let at = Date(timeIntervalSince1970: reset)
                    text += ". It resets at \(ToolPeriod.iso(at)), in \(max(1, Int((at.timeIntervalSince(now) / 60).rounded(.up)))) min"
                }
                return KafkaTools.Problem(text + (signedIn ? "." : "; without a token it is 60 an hour, with one 5,000: set GITHUB_TOKEN."))
            }
            if let wait = response.value(forHTTPHeaderField: "retry-after") {
                return KafkaTools.Problem("GitHub's secondary rate limit was hit\(detail): wait \(wait) seconds, and ask for less at a time.")
            }
            return KafkaTools.Problem("GitHub refused\(detail): the token may need Actions and Contents read on the repository.")
        case 404:
            return KafkaTools.Problem("GitHub has no \(path)\(signedIn ? ", or the token can't see it" : "; a private repository needs GITHUB_TOKEN").")
        case 410:
            return KafkaTools.Problem("GitHub no longer has \(path)\(detail): logs and runs are kept 90 days unless the repository says otherwise.")
        default:
            return KafkaTools.Problem("GitHub answered \(response.statusCode)\(detail).")
        }
    }
}

extension GitHubTools {
    /// The tokens tried in order — GITHUB_TOKEN, AI Studio's, git's — each asked for once, when the one before is
    /// missing or GitHub turned it down; the one that worked stays.
    final class Credentials: Sendable {
        struct Way: Sendable, Equatable {
            let token: String
            let label: String
        }

        private struct State {
            var index = 0
            var found: [Int: Way] = [:]
            var tried: [String] = []
            var refusedTokens: Set<String> = []
        }

        private let sources: [@Sendable () -> Way?]
        private let state = Mutex(State())

        init(_ sources: [@Sendable () -> Way?]) {
            self.sources = sources
        }

        /// The token to send now; nil when there is none left — or none at all, as for public repositories.
        func current() -> Way? {
            while true {
                let (index, known) = state.withLock { ($0.index, $0.found[$0.index]) }
                guard index < sources.count else { return nil }
                if let known { return known }
                // Asked outside the lock: git's helper may take a while.
                let way = sources[index]()
                let usable = state.withLock { state -> Bool in
                    guard let way, !way.token.isEmpty, !state.refusedTokens.contains(way.token) else {
                        if state.index == index { state.index += 1 }
                        return false
                    }
                    state.found[index] = way
                    return true
                }
                if usable, let way { return way }
            }
        }

        /// GitHub turned it down: the next is tried.
        func refused(_ way: Way) {
            state.withLock { state in
                guard state.found[state.index] == way else { return }
                state.tried.append(way.label)
                state.refusedTokens.insert(way.token)
                state.index += 1
            }
        }

        /// The tokens GitHub turned down, by where they came from.
        var tried: [String] { state.withLock { $0.tried } }
    }

    /// Keeps a redirect from being followed, so the job log's storage address is read without GitHub's token.
    final class StayPut: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }
}
