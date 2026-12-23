import Foundation

public enum JobCheck: Int32, CaseIterable, Sendable {
    case connection = 40, folder, storage, scheduler, deploy, check, rollback, access, time
}

public struct JobPreflight: Sendable {
    public let passed: [JobCheck]
    public let failed: JobCheck?
}

extension UnattendedJobs {
    /// One SSH round trip. Only the separately approved access probe executes now.
    public static func preflight(_ job: UnattendedJob, access: String, on host: any ProjectHost) async throws -> JobPreflight {
        let probe = preflightScript(job, access: access, allowed: job.isRelease == true ? GitLabReleases.schedulers : Set(JobScheduler.allCases))
        let reply = try await host.run("/bin/sh -c \(quoted(probe.script))", in: "/", timeout: .seconds(45))
        return report(reply, steps: probe.steps)
    }

    static func report(_ reply: CommandOutput, steps: [JobCheck]) -> JobPreflight {
        if !reply.timedOut, reply.status == 0, reply.output.split(separator: "\n").last == "ready" {
            return JobPreflight(passed: steps, failed: nil)
        }
        let failed = reply.timedOut ? .connection : JobCheck(rawValue: reply.status) ?? .connection
        return JobPreflight(passed: Array(steps.prefix { $0 != failed }), failed: failed)
    }

    static func preflightScript(_ job: UnattendedJob, access: String,
                                allowed: Set<JobScheduler> = Set(JobScheduler.allCases)) -> (script: String, steps: [JobCheck]) {
        var steps: [JobCheck] = [.connection]
        var script = """
        exec </dev/null
        umask 077
        shell=sh
        if command -v bash >/dev/null 2>&1; then shell=bash; fi

        """
        func requireStep(_ step: JobCheck, _ command: String) {
            steps.append(step)
            script += "{ \(command); } >/dev/null 2>&1 || exit \(step.rawValue)\n"
        }
        let folder = job.folder.trimmingCharacters(in: .whitespaces)
        let absolute = folder.isEmpty || folder == "~" || folder.hasPrefix("~/") || folder.hasPrefix("/")
        requireStep(.folder, absolute ? "cd \(folderExpression(folder))" : "false")
        requireStep(.storage, """
        base="$HOME/.ai-studio/jobs" && mkdir -p "$base" &&
        tmp=$(mktemp "$base/.probe.XXXXXXXX") &&
        ( trap 'rm -f "$tmp"' EXIT; printf 'eA==' | base64 -d > "$tmp" && [ -s "$tmp" ] )
        """)
        let candidates: [JobScheduler: String] = [
            .systemd: job.isRelease == true || job.repeats
                ? "systemctl --user show-environment && loginctl show-user \"$(id -un)\" | grep -q '^Linger=yes'"
                : "systemctl --user show-environment && command -v loginctl",
            .launchd: "[ \"$(uname)\" = Darwin ] && command -v launchctl",
            .at: job.isRelease == true ? "command -v at && pgrep -x atd && atq"
                : "command -v at && { pgrep -x atd || [ \"$(uname)\" = Darwin ]; }",
            .background: "command -v nohup && command -v sleep && command -v sh"
        ]
        let eligible: Set<JobScheduler> = job.repeats ? [.systemd] : (job.timing == .immediate ? [.background] : allowed)
        let available = JobScheduler.allCases.filter(allowed.intersection(eligible).contains).compactMap { candidates[$0] }.map { "( \($0) )" }
        var schedulerCheck = available.isEmpty ? "false" : available.joined(separator: " || ")
        if job.repeats {
            let expression = job.timing?.calendarExpression(first: job.runAt) ?? ""
            schedulerCheck += " && command -v flock && systemd-analyze calendar \(quoted(expression))"
        }
        requireStep(.scheduler, schedulerCheck)
        for (step, text) in [(JobCheck.deploy, job.deploy), (.check, job.check), (.rollback, job.rollback)] {
            let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty { requireStep(step, "printf '%s\\n' \(quoted(source)) | \"$shell\" -n") }
        }
        let command = access.trimmingCharacters(in: .whitespacesAndNewlines)
        if !command.isEmpty {
            requireStep(.access, "if [ \"$shell\" = bash ]; then bash -l -c \(quoted(command)); else sh -c \(quoted(command)); fi")
        }
        if job.timing != .immediate {
            requireStep(.time, "[ \"$(date +%s)\" -lt \(Int(job.runAt.timeIntervalSince1970)) ]")
        }
        return (script + "echo ready", steps)
    }
}
