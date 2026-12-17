import Foundation
import MCP

/// GitLab's CI over a period (the user, 2026-12-17: errors, slow ones and status, each its own command, for a
/// period): the jobs that failed, grouped by job and reason with the flaky ones marked; the slowest jobs and
/// pipelines; and how the period's pipelines went against the period before. GitLab's job lists have no time filter,
/// so they are read newest first, a page at a time, until the period is passed — at most ten pages.
extension GitLabTools {
    /// A week back from now, when a period tool is given neither `since` nor `until`.
    static let ciPeriod: TimeInterval = 7 * 86_400

    static var periodTools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let period = ToolPeriod.schema(default: "the last 7 days")
        let ref = string("A branch or tag; every ref when empty.")
        return [
            Tool(
                name: "gitlab_ci_errors",
                description: "The CI errors of a period: the jobs that failed, grouped by job and why they failed, with how often, the first and last time, the refs, and the tail of the latest one's log. A job that failed and also passed on the same commit is marked flaky.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "ref": ref,
                    "limit": .object(["type": "integer", "description": "How many groups, up to 50; 20 by default."]),
                    "logs": .object(["type": "integer", "description": "How many of the first groups get a log tail, 0 to 10; 5 by default."]),
                    "lines": .object(["type": "integer", "description": "The last so many lines of each log, 5 to 200; 30 by default."]),
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_slow_jobs",
                description: "The slowest jobs of a period, grouped by job and stage, slowest first: how many ran, their average, 95th percentile and longest duration, how long they waited for a runner, and the slowest one; and the pipelines' durations.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "ref": ref,
                    "limit": .object(["type": "integer", "description": "How many jobs, up to 50; 10 by default."]),
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
            Tool(
                name: "gitlab_ci_stats",
                description: "How CI went in a period against the period of the same length before: pipelines by status, the success rate, durations, and the same for the busiest refs.",
                inputSchema: KafkaTools.schema(period.merging([
                    "project": project, "ref": ref,
                    "limit": .object(["type": "integer", "description": "How many refs, up to 50; 10 by default."]),
                ]) { a, _ in a }, required: ["project"]),
                annotations: read
            ),
        ]
    }

    /// The answer to one of the tools above; nil for a name that isn't theirs.
    func periodAnswer(_ name: String, _ args: Arguments) async throws -> Any? {
        switch name {
        case "gitlab_ci_errors": try await ciErrors(args)
        case "gitlab_slow_jobs": try await slowJobs(args)
        case "gitlab_ci_stats": try await ciStats(args)
        default: nil
        }
    }

    // MARK: - Errors

    private func ciErrors(_ args: Arguments) async throws -> JSON {
        let project = try args.project()
        let period = try ToolPeriod.parse(args.values, default: Self.ciPeriod)
        let ref = args.text("ref")
        let lines = min(200, max(5, args.integer("lines") ?? 30))
        var logsLeft = min(10, max(0, args.integer("logs") ?? 5))
        let failed = try await periodJobs(project, scope: "failed", period: period, ref: ref)
        var answer: JSON = ["period": period.json, "failed_jobs": failed.jobs.count]
        if let ref { answer["ref"] = ref }
        guard !failed.jobs.isEmpty else {
            answer["note"] = "No job failed\(ref.map { " on \($0)" } ?? "") in the period."
            return answer
        }
        // A job that passed on the same commit failed by chance — a flaky test, a runner — not because of the code.
        // Without them the failures are still worth having, only none marked flaky.
        let passed = (try? await periodJobs(project, scope: "success", period: period, ref: ref).jobs) ?? []
        let passedOn = Set(passed.compactMap { job in Self.sha(of: job).map { "\(job["name"] as? String ?? "")|\($0)" } })

        struct Group {
            var jobs: [JSON] = []
            var flaky = 0
        }
        var groups: [String: Group] = [:]
        var order: [String] = []
        for job in failed.jobs {
            let key = "\(job["name"] as? String ?? "")|\(job["failure_reason"] as? String ?? "")"
            if groups[key] == nil { order.append(key) }
            groups[key, default: Group()].jobs.append(job)
            if let sha = Self.sha(of: job), passedOn.contains("\(job["name"] as? String ?? "")|\(sha)") { groups[key]?.flaky += 1 }
        }
        let sorted = order.compactMap { groups[$0] }.sorted { $0.jobs.count > $1.jobs.count }
        var shown: [JSON] = []
        for group in sorted.prefix(args.limit(default: 20, max: 50)) {
            // Newest first, as GitLab lists them.
            guard let latest = group.jobs.first else { continue }
            let times = group.jobs.compactMap { CIStats.date(Self.jobTime($0)) }
            var entry: JSON = ["job": latest["name"] ?? NSNull(), "stage": latest["stage"] ?? NSNull(), "count": group.jobs.count]
            if let reason = latest["failure_reason"] as? String { entry["failure_reason"] = reason }
            if let first = times.min() { entry["first"] = ToolPeriod.iso(first) }
            if let last = times.max() { entry["last"] = ToolPeriod.iso(last) }
            var refs: [String] = []
            for job in group.jobs { if let ref = job["ref"] as? String, !refs.contains(ref) { refs.append(ref) } }
            entry["refs"] = Array(refs.prefix(5))
            if group.flaky > 0 {
                entry["flaky"] = true
                entry["flaky_failures"] = group.flaky
            }
            if latest["allow_failure"] as? Bool == true { entry["allow_failure"] = true }
            var example = Self.compact(Self.pick(latest, ["id", "ref", "web_url"]))
            if let sha = Self.sha(of: latest) { example["sha"] = String(sha.prefix(8)) }
            if let pipeline = latest["pipeline"] as? JSON, let id = pipeline["id"] { example["pipeline_id"] = id }
            entry["latest"] = example
            // A job allowed to fail doesn't fail the pipeline: its log isn't worth the tokens.
            if latest["allow_failure"] as? Bool != true, logsLeft > 0, let id = latest["id"] as? Int {
                logsLeft -= 1
                entry["log_tail"] = await logTail(project, job: id, lines: lines)
            }
            shown.append(entry)
        }
        answer["groups"] = shown
        if sorted.count > shown.count { answer["more_groups"] = sorted.count - shown.count }
        if failed.capped { answer["note"] = "Only the newest \(failed.jobs.count) failed jobs were read; give a shorter period for the rest." }
        return answer
    }

    // MARK: - Slow

    private func slowJobs(_ args: Arguments) async throws -> JSON {
        let project = try args.project()
        let period = try ToolPeriod.parse(args.values, default: Self.ciPeriod)
        let ref = args.text("ref")
        let succeeded = try await periodJobs(project, scope: "success", period: period, ref: ref)
        let failed = try await periodJobs(project, scope: "failed", period: period, ref: ref)
        let jobs = succeeded.jobs + failed.jobs
        var answer: JSON = ["period": period.json, "jobs_read": jobs.count]
        if let ref { answer["ref"] = ref }

        var groups: [String: [JSON]] = [:]
        for job in jobs where (job["duration"] as? Double) != nil {
            groups["\(job["name"] as? String ?? "")|\(job["stage"] as? String ?? "")", default: []].append(job)
        }
        let ranked = groups.values.map { jobs -> (p95: Int, jobs: [JSON]) in
            (CIStats.p95(jobs.compactMap { $0["duration"] as? Double }), jobs)
        }.sorted { $0.p95 > $1.p95 }
        answer["slowest_jobs"] = ranked.prefix(args.limit(default: 10, max: 50)).map { _, jobs -> JSON in
            let slowest = jobs.max { ($0["duration"] as? Double ?? 0) < ($1["duration"] as? Double ?? 0) } ?? [:]
            var example = Self.compact(Self.pick(slowest, ["id", "status", "ref", "web_url", "finished_at"]))
            example["seconds"] = CIStats.seconds(slowest["duration"] as? Double ?? 0)
            if let pipeline = slowest["pipeline"] as? JSON, let id = pipeline["id"] { example["pipeline_id"] = id }
            return [
                "job": slowest["name"] ?? NSNull(), "stage": slowest["stage"] ?? NSNull(), "count": jobs.count,
                "duration_s": CIStats.summary(jobs.compactMap { $0["duration"] as? Double }),
                "queued_s": CIStats.summary(jobs.compactMap { $0["queued_duration"] as? Double }),
                "slowest": example,
            ]
        }
        if succeeded.capped || failed.capped { answer["note"] = "Only the newest thousand jobs of each status were read; give a shorter period for the rest." }

        let pipelines = try await periodPipelines(project, period: period, ref: ref).pipelines
        let finished = pipelines.compactMap { pipeline -> (JSON, Double)? in
            guard ["success", "failed"].contains(pipeline["status"] as? String ?? ""),
                  let seconds = CIStats.span(pipeline["created_at"], pipeline["updated_at"]) else { return nil }
            return (pipeline, seconds)
        }
        var summary: JSON = ["duration_s": CIStats.summary(finished.map(\.1)),
                             "note": "From created to finished, waiting for runners included; passed and failed pipelines only."]
        if let slowest = finished.max(by: { $0.1 < $1.1 }) {
            var example = Self.pipelineLine(slowest.0)
            example["seconds"] = CIStats.seconds(slowest.1)
            summary["slowest"] = example
        }
        answer["pipelines"] = summary
        return answer
    }

    // MARK: - Stats

    private func ciStats(_ args: Arguments) async throws -> JSON {
        let project = try args.project()
        let period = try ToolPeriod.parse(args.values, default: Self.ciPeriod)
        let before = CIStats.previous(period)
        let ref = args.text("ref")
        let now = try await periodPipelines(project, period: period, ref: ref)
        let then = try await periodPipelines(project, period: before, ref: ref)
        var answer: JSON = ["period": period.json]
        if let ref { answer["ref"] = ref }
        let current = Self.pipelineStats(now.pipelines)
        answer.merge(current) { _, new in new }

        var byRef: [String: [JSON]] = [:]
        for pipeline in now.pipelines { byRef[pipeline["ref"] as? String ?? "", default: []].append(pipeline) }
        if ref == nil {
            answer["by_ref"] = byRef.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }.prefix(args.limit(default: 10, max: 50)).map { ref, pipelines -> JSON in
                var entry = Self.pipelineStats(pipelines)
                entry["ref"] = ref
                entry.removeValue(forKey: "by_status")
                entry["failed"] = pipelines.filter { $0["status"] as? String == "failed" }.count
                return entry
            }
        }
        let previous = Self.pipelineStats(then.pipelines)
        answer["previous"] = previous.merging(["period": before.json]) { _, new in new }
        var change: JSON = ["pipelines": now.pipelines.count - then.pipelines.count]
        if let rate = CIStats.change(current["success_rate"] as? Double, previous["success_rate"] as? Double) { change["success_rate"] = rate }
        if let p95 = CIStats.change(((current["duration_s"] as? JSON)?["p95"] as? Int).map(Double.init),
                                    ((previous["duration_s"] as? JSON)?["p95"] as? Int).map(Double.init)) { change["p95_s"] = p95 }
        answer["change"] = change
        if now.capped || then.capped { answer["note"] = "Only the newest thousand pipelines of a period were read." }
        return answer
    }

    /// Pipelines counted by status, the success rate of those that passed or failed, and how long they took.
    static func pipelineStats(_ pipelines: [JSON]) -> JSON {
        var counts: [String: Int] = [:]
        for pipeline in pipelines { counts[pipeline["status"] as? String ?? "unknown", default: 0] += 1 }
        let finished = (counts["success"] ?? 0) + (counts["failed"] ?? 0)
        var stats: JSON = ["pipelines": pipelines.count, "by_status": counts]
        stats["success_rate"] = CIStats.rate(counts["success"] ?? 0, of: finished) ?? NSNull()
        stats["duration_s"] = CIStats.summary(pipelines.compactMap { pipeline -> Double? in
            guard ["success", "failed"].contains(pipeline["status"] as? String ?? "") else { return nil }
            return CIStats.span(pipeline["created_at"], pipeline["updated_at"])
        })
        return stats
    }

    // MARK: - Reading a period

    /// The project's jobs of one status that finished in the period — on `ref` when given — newest first, and
    /// whether reading stopped at the page limit before the period's start.
    func periodJobs(_ project: String, scope: String?, period: ToolPeriod, ref: String? = nil, pages: Int = 10) async throws -> (jobs: [JSON], capped: Bool) {
        var found: [JSON] = []
        for page in 1...pages {
            var query = ["per_page": "100", "page": String(page)]
            if let scope { query["scope[]"] = scope }
            let part = try await list(project + "/jobs", query)
            for job in part {
                guard let time = CIStats.date(Self.jobTime(job)), period.contains(time) else { continue }
                if let ref, job["ref"] as? String != ref { continue }
                found.append(job)
            }
            // Newest first: once a page reaches back past the period's start, the pages after are older still.
            if part.count < 100 { return (found, false) }
            if let oldest = CIStats.date(part.last?["created_at"]), oldest < period.start { return (found, false) }
        }
        return (found, true)
    }

    /// The project's pipelines updated in the period, on `ref` when given.
    func periodPipelines(_ project: String, period: ToolPeriod, ref: String?) async throws -> (pipelines: [JSON], capped: Bool) {
        var query = ["updated_after": ToolPeriod.iso(period.start), "updated_before": ToolPeriod.iso(period.end)]
        if let ref { query["ref"] = ref }
        let pipelines = try await all(project + "/pipelines", query)
        return (pipelines, pipelines.count >= 1000)
    }

    /// When a job ended — or started, or was made, for one still going.
    static func jobTime(_ job: JSON) -> Any? {
        job["finished_at"].flatMap { $0 is NSNull ? nil : $0 } ?? job["started_at"].flatMap { $0 is NSNull ? nil : $0 } ?? job["created_at"]
    }

    static func sha(of job: JSON) -> String? {
        ((job["commit"] as? JSON)?["id"] as? String) ?? ((job["pipeline"] as? JSON)?["sha"] as? String)
    }
}

extension GitLabTools.Arguments {
    /// The period asked for; nil when neither `since` nor `until` is given, for tools that list the newest without one.
    func period(default fallback: TimeInterval = GitLabTools.ciPeriod) throws -> ToolPeriod? {
        guard text("since") != nil || text("until") != nil else { return nil }
        return try ToolPeriod.parse(values, default: fallback)
    }
}
