import Foundation
import Store

/// Work a server does on its own at a set time, with this Mac off: a deploy at night. It is a script, not an agent —
/// the models' keys stay on the Mac — of three commands the user has read: what to run, how to tell it worked, and
/// how to go back to the version before when it didn't.
public struct UnattendedJob: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    /// Where the commands run, as the server sees it; `~/` is its home.
    public var folder: String
    public var runAt: Date
    public var deploy: String
    public var isRelease: Bool?
    public var timing: ServerTiming?
    public var credentialFile: String?
    public var repeats: Bool { timing?.repeats == true }
    /// Tells whether it worked — exit status 0; empty when the deploy's own status is all there is.
    public var check: String
    /// Brings the last version back; empty when a failure is only reported.
    public var rollback: String
    /// How many times the check is tried, and how long between tries: a service takes a while to come up.
    public var checkTries: Int
    public var checkWait: Int
    /// The longest one command may run, in minutes, where the server has `timeout`.
    public var limitMinutes: Int

    public init(id: UUID = UUID(), name: String, folder: String, runAt: Date, deploy: String, check: String = "", rollback: String = "",
                checkTries: Int = 5, checkWait: Int = 15, limitMinutes: Int = 60) {
        self.id = id
        self.name = name
        self.folder = folder
        self.runAt = runAt
        self.deploy = deploy
        self.check = check
        self.rollback = rollback
        self.checkTries = checkTries
        self.checkWait = checkWait
        self.limitMinutes = limitMinutes
    }
}

/// What starts the job at its time on the server, the surest the server has.
public enum JobScheduler: String, Sendable, Codable, CaseIterable {
    /// A timer of the user's systemd, kept through a restart of the server.
    case systemd
    /// A launchd agent, on a Mac.
    case launchd
    /// The `at` queue, kept through a restart.
    case at
    /// A process waiting in the background: lost if the server restarts before the time.
    case background

    public var survivesRestart: Bool { self != .background }
}

public enum UnattendedJobState: String, Sendable, Codable {
    /// Waiting for its time.
    case scheduled
    case running
    case rollingBack
    /// Deployed, and the check passed.
    case succeeded
    /// It failed, and the last version is back and passes the check.
    case rolledBack
    /// It failed, and so did going back: the server needs a person.
    case rollbackFailed
    case needsAttention
    /// It failed and there was no way back given.
    case failed
    case cancelled
    /// Its time passed and it never started: the server was off, or what was to start it was lost.
    case missed

    public var isFinal: Bool {
        switch self {
        case .scheduled, .running, .rollingBack: false
        case .succeeded, .rolledBack, .rollbackFailed, .failed, .cancelled, .missed, .needsAttention: true
        }
    }
}

/// What the server says of a job: where it is, and the end of what its commands printed.
public struct UnattendedJobStatus: Hashable, Sendable {
    public var state: UnattendedJobState
    public var scheduler: JobScheduler?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var log: String

    public init(state: UnattendedJobState, scheduler: JobScheduler? = nil, startedAt: Date? = nil, finishedAt: Date? = nil, log: String = "") {
        self.state = state
        self.scheduler = scheduler
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.log = log
    }
}

public enum UnattendedJobs {
    /// The job's folder on the server, under its home.
    public static func directory(_ id: UUID) -> String { ".ai-studio/jobs/\(id.uuidString.lowercased())" }

    static func unit(_ id: UUID) -> String { "ai-studio-job-\(id.uuidString.lowercased())" }

    /// A value inside single quotes for `sh`.
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The folder for `cd`: `~/` is the server's home, the rest is taken as written.
    static func folderExpression(_ folder: String) -> String {
        let folder = folder.trimmingCharacters(in: .whitespaces)
        if folder.isEmpty || folder == "~" { return "\"$HOME\"" }
        if folder.hasPrefix("~/") { return "\"$HOME\"/" + quoted(String(folder.dropFirst(2))) }
        return quoted(folder)
    }

    /// The files of a job in its folder: the three commands as the user wrote them, and the script that runs them.
    public static func files(_ job: UnattendedJob) -> [(name: String, content: String)] {
        func command(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" }
        var files = [(name: "deploy.sh", content: command(job.deploy))]
        if !job.check.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { files.append(("check.sh", command(job.check))) }
        if !job.rollback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { files.append(("rollback.sh", command(job.rollback))) }
        files.append(("job.sh", runner(job)))
        return files
    }

    /// The script the server runs at the time: deploy, check, and back to the last version when either fails. It
    /// writes where it is to `state` as it goes, so what happened is known whenever the Mac next looks.
    static func runner(_ job: UnattendedJob) -> String {
        """
        #!/bin/sh
        # AI Studio — \(job.name.replacingOccurrences(of: "\n", with: " "))
        umask 077
        dir="$(cd "$(dirname "$0")" && pwd)"
        cd "$dir" || exit 1
        \(startGuard(job))
        [ -f cancelled ] && exit 0
        tries=\(max(1, job.checkTries))
        wait=\(max(0, job.checkWait))
        limit=\(max(1, job.limitMinutes) * 60)
        say() { printf '%s=%s\\n' "$1" "$2" >> state; }
        stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
        if command -v bash >/dev/null 2>&1; then shell="bash -l"; else shell="sh"; fi
        if command -v timeout >/dev/null 2>&1; then limited="timeout $limit"; else limited=""; fi
        step() {
            printf '\\n=== %s · %s ===\\n' "$1" "$(stamp)" >> log
            ( cd \(folderExpression(job.folder)) && $limited $shell "$dir/$2" ) \(job.credentialFile == nil ? ">> log" : "> /dev/null") 2>&1 < /dev/null
            status=$?
            printf '=== %s: exit %s ===\\n' "$1" "$status" >> log
            return $status
        }
        checked() {
            [ -f check.sh ] || return 0
            n=1
            while :; do
                step "check $n/$tries" check.sh && return 0
                [ "$n" -ge "$tries" ] && return 1
                n=$((n + 1))
                sleep "$wait"
            done
        }
        say state running
        say startedAt "$(stamp)"
        if ! ( \(credentialCheck(job)) ); then
            echo "Credential file unavailable or unsafe." >> log
            outcome=failed
        elif \(job.isRelease == true ? "true" : "false") && [ "$(date +%s)" -gt \(Int(job.runAt.timeIntervalSince1970) + 600) ]; then
            echo "Release skipped: more than ten minutes late." >> log
            outcome=missed
        elif \(job.isRelease == true ? "true" : "false"); then
            step release deploy.sh
            case $? in
                0) outcome=succeeded ;;
                20) outcome=rolledBack ;;
                21) outcome=rollbackFailed ;;
                22) outcome=failed ;;
                *) outcome=needsAttention ;;
            esac
        elif \(credentialExport(job)) && step deploy deploy.sh && checked; then
            outcome=succeeded
        elif [ -f rollback.sh ]; then
            say state rollingBack
            if step rollback rollback.sh && checked; then outcome=rolledBack; else outcome=rollbackFailed; fi
        else
            outcome=failed
        fi
        say finishedAt "$(stamp)"
        say state "$outcome"
        if \(job.repeats ? "true" : "false"); then
            printf '%s %s\\n' "$(stamp)" "$outcome" >> history
            tail -n 60 history > recent && mv recent history
            exit 0
        fi
        # What started it isn't needed again.
        if [ -f "$HOME/.config/systemd/user/\(unit(job.id)).timer" ]; then
            systemctl --user disable --now \(unit(job.id)).timer >/dev/null 2>&1
            rm -f "$HOME/.config/systemd/user/\(unit(job.id)).timer" "$HOME/.config/systemd/user/\(unit(job.id)).service"
            systemctl --user daemon-reload >/dev/null 2>&1
        fi
        if [ -f "$HOME/Library/LaunchAgents/tech.ai-da.studio.job.\(job.id.uuidString.lowercased()).plist" ]; then
            rm -f "$HOME/Library/LaunchAgents/tech.ai-da.studio.job.\(job.id.uuidString.lowercased()).plist"
            launchctl remove tech.ai-da.studio.job.\(job.id.uuidString.lowercased()) >/dev/null 2>&1
        fi
        exit 0

        """
    }

    static func startGuard(_ job: UnattendedJob) -> String {
        guard case let .weekly(_, zone) = job.timing else { return "mkdir started 2>/dev/null || exit 0" }
        return """
        exec 9>run.lock
        flock -n 9 || exit 0
        [ ! -f cancelled ] || exit 0
        [ "$(date +%s)" -ge \(Int(job.runAt.timeIntervalSince1970)) ] || exit 0
        day=$(TZ=\(quoted(zone)) date +%F) || exit 1
        [ "$(cat last-day 2>/dev/null)" != "$day" ] || exit 0
        echo "$day" > last-day || exit 1
        : > state
        : > log
        """
    }

    /// Asks the server to start the job at its time with the surest thing it has, and says which that was.
    /// `allowed` narrows the choice, for tests.
    static func scheduling(_ job: UnattendedJob, allowed: Set<JobScheduler> = Set(JobScheduler.allCases)) -> String {
        let id = job.id.uuidString.lowercased()
        let unit = unit(job.id)
        let label = "tech.ai-da.studio.job.\(id)"
        let at = Int(job.runAt.timeIntervalSince1970)
        let calendar = job.timing?.calendarExpression(first: job.runAt)
        let immediate = job.timing == .immediate
        func wants(_ scheduler: JobScheduler) -> String {
            let eligible = job.repeats ? scheduler == .systemd : (!immediate || scheduler == .background)
            return eligible && allowed.contains(scheduler) ? "true" : "false"
        }
        return """
        dir="$HOME/\(directory(job.id))"
        at=\(at)
        \(job.repeats && calendar == nil ? "exit 1" : ":")
        chmod 700 "$dir" "$dir/job.sh"
        now=$(date +%s)
        delay=$((at - now))
        \(immediate ? "delay=0" : ":")
        if \(job.isRelease == true ? "true" : "false") && [ "$delay" -le 0 ]; then
            echo state=missed > "$dir/state"
            exit 1
        fi
        [ "$delay" -lt 0 ] && delay=0
        done_with() { printf 'scheduler=%s\\nref=%s\\n' "$1" "$2" > "$dir/sched"; echo "scheduler=$1"; exit 0; }

        # systemd's timer of this user: real unit files, so a restart of the server keeps it; it needs the user's
        # services to run with nobody signed in.
        if \(wants(.systemd)) && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
            \(job.isRelease == true || job.repeats ? ":" : "loginctl enable-linger \"$(id -un)\" >/dev/null 2>&1")
            if loginctl show-user "$(id -un)" 2>/dev/null | grep -q '^Linger=yes'; then
                units="$HOME/.config/systemd/user"
                mkdir -p "$units"
                when=$(date -u -d "@$at" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)
                \(calendar.map { "when=" + quoted($0) } ?? ":")
                if [ -n "$when" ]; then
                    printf '[Unit]\\nDescription=AI Studio job\\n\\n[Service]\\nType=oneshot\\nExecStart=/bin/sh %s/job.sh\\nTimeoutStartSec=infinity\\n' "$dir" > "$units/\(unit).service"
                    printf '[Unit]\\nDescription=AI Studio job\\n\\n[Timer]\\nOnCalendar=%s\\nPersistent=\(job.repeats ? "false" : "true")\\nAccuracySec=1s\\nUnit=\(unit).service\\n\\n[Install]\\nWantedBy=timers.target\\n' "$when" > "$units/\(unit).timer"
                    if systemctl --user daemon-reload >/dev/null 2>&1 && systemctl --user enable --now \(unit).timer >/dev/null 2>&1; then
                        done_with systemd \(unit).timer
                    fi
                    rm -f "$units/\(unit).service" "$units/\(unit).timer"
                fi
            fi
        fi

        # launchd on a Mac: an agent with the time of day; the script itself runs once.
        if \(wants(.launchd)) && [ "$(uname)" = Darwin ] && command -v launchctl >/dev/null 2>&1; then
            agents="$HOME/Library/LaunchAgents"
            mkdir -p "$agents"
            plist="$agents/\(label).plist"
            cat > "$plist" <<PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(label)</string>
        <key>ProgramArguments</key><array><string>/bin/sh</string><string>$dir/job.sh</string></array>
        <key>StartCalendarInterval</key><dict>
        <key>Month</key><integer>$(date -r "$at" +%-m)</integer><key>Day</key><integer>$(date -r "$at" +%-d)</integer>
        <key>Hour</key><integer>$(date -r "$at" +%-H)</integer><key>Minute</key><integer>$(date -r "$at" +%-M)</integer>
        </dict>
        </dict></plist>
        PLIST
            if launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1 || launchctl bootstrap "user/$(id -u)" "$plist" >/dev/null 2>&1; then
                done_with launchd \(label)
            fi
            rm -f "$plist"
        fi

        # The at queue, where its daemon runs.
        if \(wants(.at)) && command -v at >/dev/null 2>&1 && { pgrep -x atd >/dev/null 2>&1 || [ "$(uname)" = Darwin ]; }; then
            when=$(date -d "@$at" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null)
            if [ -n "$when" ]; then
                said=$(echo "/bin/sh $dir/job.sh" | at -t "$when" 2>&1)
                number=$(printf '%s\\n' "$said" | sed -n 's/^job \\([0-9][0-9]*\\) at .*/\\1/p' | tail -1)
                [ -n "$number" ] && done_with at "$number"
            fi
        fi

        # Nothing of the server's own: a process that waits. A restart of the server before the time loses it.
        if \(wants(.background)) && command -v nohup >/dev/null && command -v sleep >/dev/null && command -v sh >/dev/null; then
            if command -v setsid >/dev/null 2>&1; then
                setsid nohup sh -c 'sleep "$1"; exec /bin/sh "$2/job.sh"' job "$delay" "$dir" >/dev/null 2>&1 < /dev/null &
            else
                nohup sh -c 'sleep "$1"; exec /bin/sh "$2/job.sh"' job "$delay" "$dir" >/dev/null 2>&1 < /dev/null &
            fi
            done_with background $!
        fi
        echo "scheduler=none"
        exit 1
        """
    }

    /// Puts the job on the server and has it started at its time.
    @discardableResult
    public static func install(_ job: UnattendedJob, on host: any ProjectHost, allowed: Set<JobScheduler> = Set(JobScheduler.allCases)) async throws -> JobScheduler {
        guard !(job.isRelease == true && job.timing != nil),
              !job.repeats || job.timing?.calendarExpression(first: job.runAt) != nil else {
            throw HostFailure("Invalid server schedule.")
        }
        let directory = directory(job.id)
        let made = try await host.run("umask 077 && mkdir -p \"$HOME/\(directory)\" && cd \"$HOME/\(directory)\" && chmod 700 . && rm -rf started state log sched cancelled && pwd", in: "/", timeout: .seconds(30))
        guard made.status == 0, let path = made.output.split(separator: "\n").last.map(String.init), path.hasPrefix("/") else {
            throw HostFailure("The server couldn’t make the job’s folder: \(made.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        for file in files(job) {
            try await host.write(Data(file.content.utf8), to: path + "/" + file.name)
        }
        let scheduled = try await host.run(scheduling(job, allowed: allowed), in: "/", timeout: .seconds(60))
        let name = scheduled.output.split(separator: "\n").last { $0.hasPrefix("scheduler=") }.map { String($0.dropFirst("scheduler=".count)) }
        guard scheduled.status == 0, let name, let scheduler = JobScheduler(rawValue: name) else {
            throw HostFailure("The server has nothing to start the job with at its time: no systemd timer, launchd, at or background process worked.")
        }
        return scheduler
    }

    /// Where the job is, read from the server.
    public static func status(of job: UnattendedJob, on host: any ProjectHost, now: Date = .now) async throws -> UnattendedJobStatus {
        let directory = directory(job.id)
        let read = try await host.run(
            "cd \"$HOME/\(directory)\" 2>/dev/null || { echo '---GONE---'; exit 0; }; [ -f cancelled ] && echo cancelled=yes; cat sched state 2>/dev/null; echo '---LOG---'; tail -n 60 history 2>/dev/null; tail -c 20000 log 2>/dev/null; true",
            in: "/", timeout: .seconds(30), limit: 200_000
        )
        guard read.status == 0 else { throw HostFailure(read.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return status(from: read.output, runAt: job.runAt, now: now, repeating: job.repeats)
    }

    /// The answer of `status(of:on:)` read: the last word on each line of `state` wins.
    static func status(from output: String, runAt: Date, now: Date, repeating: Bool = false) -> UnattendedJobStatus {
        if output.contains("---GONE---") { return UnattendedJobStatus(state: .missed) }
        let parts = output.components(separatedBy: "---LOG---\n")
        var values: [String: String] = [:]
        for line in (parts.first ?? "").split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        let stamps = ISO8601DateFormatter()
        var state = values["state"].flatMap(UnattendedJobState.init(rawValue:)) ?? .scheduled
        if values["cancelled"] != nil, repeating || values["state"] == nil { state = .cancelled }
        // Ten minutes past its time and not started: what was to start it is gone.
        if !repeating, state == .scheduled, now.timeIntervalSince(runAt) > 600 { state = .missed }
        return UnattendedJobStatus(state: state, scheduler: values["scheduler"].flatMap(JobScheduler.init(rawValue:)),
                                   startedAt: values["startedAt"].flatMap(stamps.date(from:)), finishedAt: values["finishedAt"].flatMap(stamps.date(from:)),
                                   log: parts.count > 1 ? parts[1...].joined(separator: "---LOG---\n") : "")
    }

    /// Takes a job that hasn't started off the server's schedule; one that runs is left to finish.
    public static func cancel(_ job: UnattendedJob, on host: any ProjectHost) async throws {
        let directory = directory(job.id)
        let unit = unit(job.id)
        let label = "tech.ai-da.studio.job.\(job.id.uuidString.lowercased())"
        let script = """
        dir="$HOME/\(directory)"
        cd "$dir" 2>/dev/null || exit 0
        \(job.repeats ? "exec 9>run.lock; flock -n 9 || exit 3" : "[ -d started ] && { echo running; exit 3; }")
        touch cancelled || exit 1
        scheduler=$(sed -n 's/^scheduler=//p' sched 2>/dev/null)
        ref=$(sed -n 's/^ref=//p' sched 2>/dev/null)
        case "$scheduler" in
        systemd)
            systemctl --user disable --now \(unit).timer >/dev/null 2>&1
            rm -f "$HOME/.config/systemd/user/\(unit).timer" "$HOME/.config/systemd/user/\(unit).service"
            systemctl --user daemon-reload >/dev/null 2>&1 ;;
        launchd)
            launchctl remove \(label) >/dev/null 2>&1
            rm -f "$HOME/Library/LaunchAgents/\(label).plist" ;;
        at) [ -n "$ref" ] && atrm "$ref" >/dev/null 2>&1 ;;
        background) [ -n "$ref" ] && { pkill -P "$ref" >/dev/null 2>&1; kill "$ref" >/dev/null 2>&1; } ;;
        esac
        exit 0
        """
        let said = try await host.run(script, in: "/", timeout: .seconds(30))
        if said.status == 3 { throw HostFailure("The job has already started; it is left to finish.") }
        guard said.status == 0 else { throw HostFailure(said.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Removes a finished or cancelled job's folder from the server.
    public static func remove(_ job: UnattendedJob, on host: any ProjectHost) async throws {
        _ = try await host.run("rm -rf \"$HOME/\(directory(job.id))\"", in: "/", timeout: .seconds(30))
    }
}
