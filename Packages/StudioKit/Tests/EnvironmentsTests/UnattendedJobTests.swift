import Foundation
import Testing
@testable import Environments

/// Runs a job's script as the server would at its time, in a folder of its own, and reads what it left.
private func ran(_ job: UnattendedJob) throws -> UnattendedJobStatus {
    let folder = FileManager.default.temporaryDirectory.appending(path: "job-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for file in UnattendedJobs.files(job) { try Data(file.content.utf8).write(to: folder.appending(path: file.name)) }
    func sh(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = arguments
        process.environment = ["HOME": folder.path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    _ = try sh([folder.appending(path: "job.sh").path])
    // Started twice, it runs once.
    _ = try sh([folder.appending(path: "job.sh").path])
    let output = try sh(["-c", "cd '\(folder.path)'; cat state; echo '---LOG---'; cat log"])
    return UnattendedJobs.status(from: output, runAt: job.runAt, now: job.runAt)
}

private func job(deploy: String, check: String = "", rollback: String = "") -> UnattendedJob {
    UnattendedJob(name: "Release", folder: "/tmp", runAt: .now, deploy: deploy, check: check, rollback: rollback, checkTries: 2, checkWait: 0)
}

@Suite struct UnattendedJobTests {
    @Test func aDeployThatPassesItsCheckSucceeds() throws {
        let status = try ran(job(deploy: "echo deployed 2.0 in $(pwd)", check: "true", rollback: "echo back"))
        #expect(status.state == .succeeded)
        #expect(status.log.contains("deployed 2.0 in /"))
        #expect(!status.log.contains("back"))
        #expect(status.startedAt != nil && status.finishedAt != nil)
        #expect(status.log.components(separatedBy: "=== deploy ·").count == 2)
    }

    @Test func aFailedDeployGoesBackToTheLastVersion() throws {
        let status = try ran(job(deploy: "echo trying; exit 7", check: "true", rollback: "echo back to 1.9"))
        #expect(status.state == .rolledBack)
        #expect(status.log.contains("deploy: exit 7"))
        #expect(status.log.contains("back to 1.9"))
    }

    @Test func aDeployThatFailsItsCheckGoesBackAndIsCheckedAgain() throws {
        // The check passes only once the rollback has put the old version back.
        let status = try ran(job(deploy: "echo new > \"$HOME/version\"", check: "grep -q old \"$HOME/version\"", rollback: "echo old > \"$HOME/version\""))
        #expect(status.state == .rolledBack)
        #expect(status.log.contains("check 2/2"))
    }

    @Test func aRollbackThatFailsSaysTheServerNeedsAPerson() throws {
        #expect(try ran(job(deploy: "false", check: "true", rollback: "exit 3")).state == .rollbackFailed)
        #expect(try ran(job(deploy: "true", check: "false", rollback: "true")).state == .rollbackFailed)
    }

    @Test func withNoWayBackAFailureIsOnlyReported() throws {
        #expect(try ran(job(deploy: "false")).state == .failed)
        #expect(try ran(job(deploy: "true")).state == .succeeded)
    }

    @Test func theServersAnswerIsRead() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let waiting = UnattendedJobs.status(from: "scheduler=systemd\nref=x.timer\n---LOG---\n", runAt: at, now: at.addingTimeInterval(-60))
        #expect(waiting.state == .scheduled)
        #expect(waiting.scheduler == .systemd)
        #expect(UnattendedJobs.status(from: "scheduler=background\nref=1\n---LOG---\n", runAt: at, now: at.addingTimeInterval(3600)).state == .missed)
        #expect(UnattendedJobs.status(from: "cancelled=yes\nscheduler=at\nref=4\n---LOG---\n", runAt: at, now: at.addingTimeInterval(3600)).state == .cancelled)
        #expect(UnattendedJobs.status(from: "---GONE---\n", runAt: at, now: at).state == .missed)
        let running = UnattendedJobs.status(from: "scheduler=at\nstate=running\nstartedAt=2026-12-15T00:00:00Z\nstate=rollingBack\n---LOG---\nline\n", runAt: at, now: at.addingTimeInterval(3600))
        #expect(running.state == .rollingBack)
        #expect(running.log == "line\n")
    }

    @Test func aFolderInTheServersHomeAndQuotesAreKept() {
        #expect(UnattendedJobs.folderExpression("~/apps/it's") == "\"$HOME\"/'apps/it'\\''s'")
        #expect(UnattendedJobs.folderExpression("") == "\"$HOME\"")
        #expect(UnattendedJobs.folderExpression("/srv/app") == "'/srv/app'")
    }
}

/// On a real server, only when asked: `STUDIO_JOB_HOST=user@host swift test --filter UnattendedJobLive`. Each way of
/// starting a job the server has is tried with a job a minute ahead that fails its check and goes back.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_JOB_HOST"] != nil), .serialized) struct UnattendedJobLiveTests {
    private var host: SSHHost {
        let parts = (ProcessInfo.processInfo.environment["STUDIO_JOB_HOST"] ?? "").split(separator: "@").map(String.init)
        return parts.count == 2 ? SSHHost(host: parts[1], login: .init(user: parts[0])) : SSHHost(host: parts.first ?? "")
    }

    @Test(arguments: [JobScheduler.systemd, .at, .background]) func aJobRunsAtItsTimeAndGoesBack(_ scheduler: JobScheduler) async throws {
        let host = host
        let job = UnattendedJob(name: "Live \(scheduler.rawValue)", folder: "~", runAt: .now.addingTimeInterval(scheduler == .at ? 61 : 20),
                                deploy: "echo new > \"$HOME/.ai-studio/jobs/live-version\"; echo deployed on $(hostname)",
                                check: "grep -q old \"$HOME/.ai-studio/jobs/live-version\"",
                                rollback: "echo old > \"$HOME/.ai-studio/jobs/live-version\"; echo rolled back", checkTries: 2, checkWait: 1)
        let used: JobScheduler
        do { used = try await UnattendedJobs.install(job, on: host, allowed: [scheduler]) } catch {
            print("\(scheduler.rawValue): not on this server — \(error.localizedDescription)")
            return
        }
        #expect(used == scheduler)
        #expect(try await UnattendedJobs.status(of: job, on: host).state == .scheduled)
        var status = UnattendedJobStatus(state: .scheduled)
        for _ in 0..<40 {
            try await Task.sleep(for: .seconds(5))
            status = try await UnattendedJobs.status(of: job, on: host)
            if status.state.isFinal { break }
        }
        print("\(scheduler.rawValue): \(status.state.rawValue)\n\(status.log)")
        #expect(status.state == .rolledBack)
        #expect(status.scheduler == scheduler)
        #expect(status.log.contains("rolled back"))
        try await UnattendedJobs.remove(job, on: host)
    }

    @Test func aJobNotStartedIsCancelled() async throws {
        let host = host
        let job = UnattendedJob(name: "Live cancel", folder: "~", runAt: .now.addingTimeInterval(3600), deploy: "echo should not run")
        let used = try await UnattendedJobs.install(job, on: host)
        print("default scheduler: \(used.rawValue)")
        try await UnattendedJobs.cancel(job, on: host)
        #expect(try await UnattendedJobs.status(of: job, on: host).state == .cancelled)
        let left = try await host.run("systemctl --user list-timers --all 2>/dev/null | grep -c \(UnattendedJobs.unit(job.id)); atq 2>/dev/null | wc -l", in: "/", timeout: .seconds(20))
        print("left on the server: \(left.output)")
        try await UnattendedJobs.remove(job, on: host)
    }
}
