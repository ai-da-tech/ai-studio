import Foundation

public enum JobCheck: Int32, CaseIterable, Sendable {
    case connection = 40, folder, storage, scheduler, deploy, check, rollback, access, time, credential
}

public struct JobPreflight: Sendable {
    public let passed: [JobCheck]
    public let failed: JobCheck?
}

extension UnattendedJobs {
    static func credentialExport(_ job: UnattendedJob) -> String {
        guard let file = job.credentialFile else { return "true" }
        return "export AI_STUDIO_SECRET_FILE=\"$HOME/.ai-studio/secrets/\"" + quoted(file)
    }

    static func credentialCheck(_ job: UnattendedJob) -> String {
        guard let file = job.credentialFile else { return "true" }
        guard job.isRelease != true, file.utf8.count <= 128,
              file.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil else { return "false" }
        return """
        \(credentialExport(job)) &&
        for parent in "$HOME/.ai-studio" "$HOME/.ai-studio/secrets"; do
            [ ! -L "$parent" ] && [ -n "$(find "$parent" -prune -type d -user "$(id -un)" ! -perm -020 ! -perm -002 -print)" ] || exit \(JobCheck.credential.rawValue)
        done &&
        [ ! -L "$AI_STUDIO_SECRET_FILE" ] && [ -f "$AI_STUDIO_SECRET_FILE" ] &&
        [ -r "$AI_STUDIO_SECRET_FILE" ] && [ -s "$AI_STUDIO_SECRET_FILE" ] &&
        [ -n "$(find "$AI_STUDIO_SECRET_FILE" -type f -user "$(id -un)" \\( -perm 600 -o -perm 400 \\) -print)" ]
        """
    }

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
        if job.credentialFile != nil { requireStep(.credential, credentialCheck(job)) }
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
