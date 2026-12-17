import Foundation
import MCP

/// What GitLab's built-in server says about builds and releases: how a ref's latest pipeline stands, which jobs of
/// it failed and why, a log's tail for each, releases with the state of the pipeline that built their tag, tags,
/// jobs across a pipeline or a project, and deployments. All of it only reads. Shapes are kept short — null
/// fields left out, SHAs cut to eight characters — because agents read every answer again on each step.
extension GitLabTools {
    /// A call's arguments, read as the tools' schemas promise and as models tend to give them.
    struct Arguments {
        let values: [String: Value]

        init(_ values: [String: Value]) { self.values = values }

        func text(_ key: String) -> String? {
            let value = values[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }

        func integer(_ key: String) -> Int? {
            // Held within reach: a model's 1e20 would stop the server.
            values[key]?.intValue ?? values[key]?.doubleValue.flatMap { $0.isFinite ? Int(exactly: min(max($0.rounded(), -1e9), 1e9)) : nil }
                ?? values[key]?.stringValue.flatMap { Int($0.trimmingCharacters(in: .init(charactersIn: "#! "))) }
        }

        func flag(_ key: String, default fallback: Bool) -> Bool {
            values[key]?.boolValue ?? fallback
        }

        func required(_ key: String) throws -> String {
            guard let value = text(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }

        func number(_ key: String) throws -> Int {
            guard let value = integer(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }

        func project() throws -> String { "projects/" + GitLabTools.segment(try required("project")) }

        func limit(default fallback: Int = 20, max most: Int = 100) -> Int {
            min(most, max(1, integer("limit") ?? fallback))
        }
    }

    static var ciTools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let statuses = Value.object(["type": "string", "enum": ["created", "pending", "running", "success", "failed", "canceled", "skipped", "manual"]])
        // Optional on the lists: without since or until they show the newest, as they always did.
        let period = ToolPeriod.schema(default: "none — the newest, whenever they ran")
        return [
            Tool(
                name: "gitlab_pipeline_status",
                description: "How the latest pipeline of a branch, tag, commit or merge request stands: its status, jobs counted by status and the failed jobs with why they failed. The project's default branch when no ref is given. Logs: gitlab_job_log, or gitlab_failing_pipelines for all at once.",
                inputSchema: KafkaTools.schema([
                    "project": project, "ref": string("A branch or tag; the default branch when empty."),
                    "sha": string("A commit's SHA, whole or its start, instead of a ref."), "merge_request": .object(["type": "integer", "description": "A merge request's number, for its head pipeline."]),
                ], required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_failing_pipelines",
                description: "What is failing on a branch or tag: its newest pipelines that failed — with the latest pipeline's status, whether a later one passed since — each with its failed jobs, why they failed and the tail of their logs. The default branch when no ref is given; with since or until, the pipelines updated in that period. For every failure of a period grouped, gitlab_ci_errors.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "ref": string("A branch or tag; the default branch when empty."),
                    "limit": .object(["type": "integer", "description": "How many failed pipelines, up to 10; 3 by default. Logs are read only for those no later pipeline has passed after."]),
                    "lines": .object(["type": "integer", "description": "The last so many lines of each failed job's log, 5 to 200; 30 by default."]),
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_list_jobs",
                description: "Jobs (builds) of one pipeline, or of the whole project newest first, with their stage, status, duration and why a failed one failed; with since or until, those that finished in that period.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "pipeline_id": .object(["type": "integer", "description": "One pipeline's jobs; the project's newest jobs when empty."]),
                    "status": statuses, "limit": limit,
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_list_releases",
                description: "A project's releases, newest first: the tag, name, date, commit, number of assets and — to see whether the build of the tag passed — the status of the tag's latest pipeline.",
                inputSchema: KafkaTools.schema([
                    "project": project, "limit": .object(["type": "integer", "description": "Up to 50; 10 by default."]),
                    "pipelines": .object(["type": "boolean", "description": "The tag's pipeline status for the first 10; true by default."]),
                ], required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_get_release",
                description: "A release: its notes, asset links, milestones, and the tag's latest pipeline with its jobs by status and the failed ones.",
                inputSchema: KafkaTools.schema(["project": project, "tag_name": string("The release's tag.")], required: ["project", "tag_name"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_list_tags",
                description: "A project's tags, most recently updated first, with their commit and whether a release was made from them.",
                inputSchema: KafkaTools.schema(["project": project, "search": string("Words in the tag's name; ^v for a prefix."), "limit": limit], required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_list_deployments",
                description: "A project's deployments, newest first: environment, ref, commit, status and the job and pipeline that deployed; with since or until, those updated in that period.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "environment": string("An environment's name, such as production."),
                    "status": .object(["type": "string", "enum": ["created", "running", "success", "failed", "canceled", "blocked"]]), "limit": limit,
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
        ] + periodTools
    }

    /// The answer to one of the tools above; nil for a name that isn't theirs.
    func ciAnswer(_ name: String, _ args: Arguments) async throws -> Any? {
        switch name {
        case "gitlab_pipeline_status":
            let project = try args.project()
            var found: JSON = [:]
            let id: Int
            if let iid = args.integer("merge_request") {
                let request = try await object(project + "/merge_requests/\(iid)")
                found["merge_request"] = iid
                guard let head = ((request["head_pipeline"] as? JSON) ?? (request["pipeline"] as? JSON))?["id"] as? Int else {
                    found["pipeline"] = "The merge request has no pipeline."
                    return found
                }
                id = head
            } else {
                var query = ["per_page": "1"]
                if let sha = args.text("sha") {
                    // GitLab matches pipelines by the full SHA only, and the answers here give eight characters.
                    query["sha"] = try await fullSHA(sha, in: project)
                    found["sha"] = String(sha.prefix(8))
                } else {
                    let ref = try await ref(args, in: project)
                    query["ref"] = ref
                    found["ref"] = ref
                }
                guard let latest = try await list(project + "/pipelines", query).first?["id"] as? Int else {
                    found["pipeline"] = "No pipeline found."
                    return found
                }
                id = latest
            }
            return found.merging(try await digest(project, pipeline: id)) { _, new in new } as JSON
        case "gitlab_failing_pipelines":
            return try await failing(args)
        case "gitlab_list_jobs":
            let project = try args.project()
            var query = ["per_page": String(args.limit())]
            if let status = args.text("status") { query["scope[]"] = status }
            if let period = try args.period() {
                // Job lists have no time filter: a pipeline's are read whole, the project's newest first until the
                // period is passed.
                let jobs = if let id = args.integer("pipeline_id") {
                    try await all(project + "/pipelines/\(id)/jobs", args.text("status").map { ["scope[]": $0] } ?? [:])
                        .filter { CIStats.date(Self.jobTime($0)).map(period.contains) ?? false }
                } else {
                    try await periodJobs(project, scope: args.text("status"), period: period).jobs
                }
                return jobs.prefix(args.limit()).map(Self.job)
            }
            let path = args.integer("pipeline_id").map { project + "/pipelines/\($0)/jobs" } ?? project + "/jobs"
            return try await list(path, query).map(Self.job)
        case "gitlab_list_releases":
            let project = try args.project()
            let releases = try await list(project + "/releases", ["per_page": String(args.limit(default: 10, max: 50))])
            let wantsPipelines = args.flag("pipelines", default: true)
            var shown: [JSON] = []
            for (index, release) in releases.enumerated() {
                var entry = Self.release(release)
                if wantsPipelines, index < 10, let tag = release["tag_name"] as? String,
                   let pipeline = try? await list(project + "/pipelines", ["ref": tag, "scope": "tags", "per_page": "1"]).first {
                    entry["pipeline"] = Self.pipelineLine(pipeline)
                }
                shown.append(entry)
            }
            return shown
        case "gitlab_get_release":
            let project = try args.project()
            let tag = try args.required("tag_name")
            let raw = try await object(project + "/releases/" + Self.segment(tag))
            var release = Self.release(raw)
            release["description"] = raw["description"]
            if let assets = raw["assets"] as? JSON, let links = assets["links"] as? [JSON], !links.isEmpty {
                release["asset_links"] = links.map { Self.compact(Self.pick($0, ["name", "url", "link_type"])) }
            }
            if let milestones = (raw["milestones"] as? [JSON])?.compactMap({ $0["title"] }), !milestones.isEmpty { release["milestones"] = milestones }
            do {
                if let id = try await list(project + "/pipelines", ["ref": tag, "scope": "tags", "per_page": "1"]).first?["id"] as? Int {
                    release["pipeline"] = try await digest(project, pipeline: id)
                } else {
                    release["pipeline"] = "No pipeline ran for the tag \(tag)."
                }
            } catch {
                release["pipeline"] = "Its pipeline wasn't read: \(error.localizedDescription)"
            }
            return release
        case "gitlab_list_tags":
            var query = ["per_page": String(args.limit()), "order_by": "updated", "sort": "desc"]
            if let search = args.text("search") { query["search"] = search }
            return try await list(try args.project() + "/repository/tags", query).map { tag in
                var entry: JSON = ["name": tag["name"] ?? NSNull()]
                if let commit = tag["commit"] as? JSON {
                    entry["commit"] = commit["short_id"] ?? String((commit["id"] as? String ?? "").prefix(8))
                    entry["title"] = commit["title"]
                    entry["created_at"] = commit["created_at"]
                }
                entry["released"] = tag["release"] is JSON
                return Self.compact(entry)
            }
        case "gitlab_list_deployments":
            var query = ["per_page": String(args.limit()), "order_by": "created_at", "sort": "desc"]
            if let period = try args.period() {
                // GitLab takes updated_after and updated_before only ordered by updated_at.
                query["order_by"] = "updated_at"
                query["updated_after"] = ToolPeriod.iso(period.start)
                query["updated_before"] = ToolPeriod.iso(period.end)
            }
            if let environment = args.text("environment") { query["environment"] = environment }
            if let status = args.text("status") { query["status"] = status }
            return try await list(try args.project() + "/deployments", query).map(Self.deployment)
        default:
            return try await periodAnswer(name, args)
        }
    }

    // MARK: - Failing

    /// The newest failed pipelines of a ref, each with its failed jobs; for those still standing — no later pipeline
    /// passed — the tails of the logs, so the agent sees why without another call.
    private func failing(_ args: Arguments) async throws -> JSON {
        let project = try args.project()
        let ref = try await ref(args, in: project)
        let wanted = args.limit(default: 3, max: 10)
        let lines = min(200, max(5, args.integer("lines") ?? 30))
        var query = ["ref": ref, "per_page": "30"]
        let period = try args.period()
        if let period {
            query["per_page"] = "100"
            query["updated_after"] = ToolPeriod.iso(period.start)
            query["updated_before"] = ToolPeriod.iso(period.end)
        }
        let recent = try await list(project + "/pipelines", query)
        var answer: JSON = ["ref": ref]
        if let period { answer["period"] = period.json }
        guard let newest = recent.first else {
            answer["note"] = "No pipelines ran for \(ref)\(period == nil ? "" : " in the period")."
            return answer
        }
        answer["latest"] = Self.pipelineLine(newest)
        var failed: [JSON] = []
        var logsLeft = 6
        for pipeline in recent where pipeline["status"] as? String == "failed" {
            guard failed.count < wanted, let id = pipeline["id"] as? Int else { break }
            var entry = Self.pipelineLine(pipeline)
            if recent.contains(where: { ($0["id"] as? Int ?? 0) > id && $0["status"] as? String == "success" }) {
                entry["superseded_by_success"] = true
            } else {
                var jobs: [JSON] = []
                for job in try await list(project + "/pipelines/\(id)/jobs", ["per_page": "100", "scope[]": "failed"]) {
                    var shown = Self.job(job)
                    // Jobs allowed to fail don't fail the pipeline: listed, but their logs aren't worth the tokens.
                    if job["allow_failure"] as? Bool != true, logsLeft > 0, let jobID = job["id"] as? Int {
                        logsLeft -= 1
                        shown["log_tail"] = await logTail(project, job: jobID, lines: lines)
                    }
                    jobs.append(shown)
                }
                entry["failed_jobs"] = jobs
                // A trigger job fails with the child or downstream pipeline it started: their failed jobs are why.
                let downstream = await failedDownstream(project, pipeline: id)
                if !downstream.isEmpty {
                    var children: [JSON] = []
                    for (path, child) in downstream {
                        var shown = Self.pipelineLine(child)
                        var childJobs: [JSON] = []
                        guard let childID = child["id"] as? Int else { continue }
                        for job in (try? await list(path + "/pipelines/\(childID)/jobs", ["per_page": "100", "scope[]": "failed"])) ?? [] {
                            var line = Self.job(job)
                            if job["allow_failure"] as? Bool != true, logsLeft > 0, let jobID = job["id"] as? Int {
                                logsLeft -= 1
                                line["log_tail"] = await logTail(path, job: jobID, lines: lines)
                            }
                            childJobs.append(line)
                        }
                        shown["failed_jobs"] = childJobs
                        children.append(shown)
                    }
                    entry["failed_downstream"] = children
                }
            }
            failed.append(entry)
        }
        answer["failed"] = failed
        if failed.isEmpty { answer["note"] = "None of the newest \(recent.count) pipelines of \(ref)\(period == nil ? "" : " in the period") failed." }
        return answer
    }

    func logTail(_ project: String, job: Int, lines: Int) async -> String {
        do {
            // Its end only, where GitLab serves part of it; else only the end is read — a log may run to 100 MB.
            let data = try await request("GET", project + "/jobs/\(job)/trace", headers: ["Range": "bytes=-\(Self.logBytes)"])
            return Self.tail(Self.withoutHousekeeping(Self.plain(String(decoding: data.suffix(Self.logBytes), as: UTF8.self))), lines: lines)
        } catch {
            return "Log not read: \(error.localizedDescription)"
        }
    }

    /// A failed job's log without what the runner does after the script — after_script, cache, artifacts, cleaning
    /// up — which would fill a short tail in place of why the job failed; GitLab's closing "ERROR: Job failed" stays.
    static func withoutHousekeeping(_ log: String) -> String {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        let markers = ["Running after_script", "Saving cache", "Uploading artifacts", "Cleaning up project directory", "Cleaning up file based variables"]
        guard let start = lines.firstIndex(where: { line in markers.contains { line.hasPrefix($0) } }) else { return log }
        let verdict = lines[start...].filter { $0.hasPrefix("ERROR: Job failed") }
        return (lines[..<start] + verdict).joined(separator: "\n")
    }

    /// How much of a log's end is read: room for 200 long lines and the noise around them.
    static let logBytes = 256 * 1024

    /// The last `lines` non-empty lines, each cut at 300 characters; a line a progress bar rewrote with `\r` as it
    /// last stood.
    static func tail(_ log: String, lines: Int) -> String {
        let all = log.split(separator: "\n")
            .map { ($0.split(separator: "\r").last.map(String.init) ?? "").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let head = all.count > lines ? ["… \(all.count - lines) earlier lines"] : []
        return (head + all.suffix(lines).map { $0.count > 300 ? String($0.prefix(300)) + "…" : $0 }).joined(separator: "\n")
    }

    // MARK: - Pieces

    /// The ref asked for, or the project's default branch.
    private func ref(_ args: Arguments, in project: String) async throws -> String {
        if let ref = args.text("ref") { return ref }
        guard let branch = try await object(project)["default_branch"] as? String, !branch.isEmpty else {
            throw KafkaTools.Problem("The project has no default branch; give ref.")
        }
        return branch
    }

    /// A pipeline with its jobs counted by status and the failed ones listed — those of a child or downstream
    /// pipeline its trigger jobs started too, once.
    func digest(_ project: String, pipeline id: Int, downstream: Bool = true) async throws -> JSON {
        var pipeline = Self.shortSHA(Self.compact(Self.pick(try await object(project + "/pipelines/\(id)"),
                                                            ["id", "status", "ref", "sha", "source", "duration", "created_at", "finished_at", "web_url", "yaml_errors"])))
        let jobs = try await all(project + "/pipelines/\(id)/jobs")
        var counts: [String: Int] = [:]
        for job in jobs { counts[job["status"] as? String ?? "unknown", default: 0] += 1 }
        pipeline["jobs"] = counts
        let failed = jobs.filter { $0["status"] as? String == "failed" }
        if !failed.isEmpty { pipeline["failed_jobs"] = failed.map(Self.job) }
        if downstream {
            var children: [JSON] = []
            for (path, child) in await failedDownstream(project, pipeline: id) {
                guard let childID = child["id"] as? Int, let shown = try? await digest(path, pipeline: childID, downstream: false) else { continue }
                children.append(shown)
            }
            if !children.isEmpty { pipeline["failed_downstream"] = children }
        }
        return pipeline
    }

    /// Every page of a list, up to a thousand entries: a pipeline of more than a hundred jobs counted whole.
    func all(_ path: String, _ query: [String: String] = [:]) async throws -> [JSON] {
        var found: [JSON] = []
        for page in 1...10 {
            let part = try await list(path, query.merging(["per_page": "100", "page": String(page)]) { _, new in new })
            found += part
            if part.count < 100 { break }
        }
        return found
    }

    /// The pipelines a pipeline's failed trigger jobs started — a child's, another project's — with the project
    /// each is in. Empty when none failed, or they couldn't be read.
    func failedDownstream(_ project: String, pipeline id: Int) async -> [(String, JSON)] {
        guard let bridges = try? await list(project + "/pipelines/\(id)/bridges", ["per_page": "100"]) else { return [] }
        return bridges.compactMap { bridge in
            guard bridge["status"] as? String == "failed", let child = bridge["downstream_pipeline"] as? JSON else { return nil }
            let path = (child["project_id"] as? Int).map { "projects/\($0)" } ?? project
            return (path, child)
        }
    }

    /// A commit's whole SHA from the start of it, as GitLab finds pipelines by.
    func fullSHA(_ sha: String, in project: String) async throws -> String {
        guard sha.count < 40 else { return sha }
        guard let id = try await object(project + "/repository/commits/" + Self.segment(sha))["id"] as? String else { return sha }
        return id
    }

    static func compact(_ object: JSON) -> JSON {
        object.filter { !($0.value is NSNull) }
    }

    static func shortSHA(_ object: JSON) -> JSON {
        var object = object
        if let sha = object["sha"] as? String { object["sha"] = String(sha.prefix(8)) }
        return object
    }

    static func pipelineLine(_ pipeline: JSON) -> JSON {
        shortSHA(compact(pick(pipeline, ["id", "status", "ref", "sha", "source", "created_at", "updated_at", "web_url"])))
    }

    static func job(_ job: JSON) -> JSON {
        var shown = compact(pick(job, ["id", "name", "stage", "status", "ref", "duration", "failure_reason", "finished_at", "web_url"]))
        if job["allow_failure"] as? Bool == true { shown["allow_failure"] = true }
        if let pipeline = job["pipeline"] as? JSON, let id = pipeline["id"] { shown["pipeline_id"] = id }
        return shown
    }

    static func release(_ release: JSON) -> JSON {
        var shown = compact(pick(release, ["tag_name", "name", "released_at", "author"]))
        if release["upcoming_release"] as? Bool == true { shown["upcoming"] = true }
        if let commit = release["commit"] as? JSON { shown["commit"] = commit["short_id"] ?? String((commit["id"] as? String ?? "").prefix(8)) }
        if let links = release["_links"] as? JSON, let url = links["self"] { shown["web_url"] = url }
        if let assets = release["assets"] as? JSON, let count = assets["count"] { shown["assets"] = count }
        return shown
    }

    static func deployment(_ deployment: JSON) -> JSON {
        var shown = compact(pick(deployment, ["iid", "status", "ref", "sha", "created_at", "updated_at", "user"]))
        shown = shortSHA(shown)
        if let environment = deployment["environment"] as? JSON { shown["environment"] = environment["name"] }
        if let job = deployment["deployable"] as? JSON {
            shown["job"] = compact(pick(job, ["id", "name", "status", "web_url"]))
            if let pipeline = job["pipeline"] as? JSON { shown["pipeline"] = compact(pick(pipeline, ["id", "status", "web_url"])) }
        }
        return shown
    }
}
