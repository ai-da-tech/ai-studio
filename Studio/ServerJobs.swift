import AgentKit
import Environments
import Foundation
import Observation
import Orchestration
import Secrets
import Store

/// The jobs handed to servers — a deploy at night that checks itself and goes back when it fails — and what each
/// server last said of its own. AI Studio puts a job on the server and reads the outcome when it is next open; the
/// server does the work alone, so this Mac may be off at the time.
@MainActor
@Observable
final class ServerJobs {
    private(set) var jobs: [ServerJob] = []
    private(set) var errorMessage: String?
    /// The jobs a server is being asked about now.
    private(set) var busy: Set<ServerJob.ID> = []
    private let store: ServerJobStore?

    static let interval: Duration = .seconds(120)

    init(store: ServerJobStore?) {
        self.store = store
        guard let store else { return }
        Task { [weak self] in
            do { for try await jobs in store.changes() { self?.jobs = jobs } } catch { self?.errorMessage = error.localizedDescription }
        }
        #if DEBUG
        // The demo's jobs are for looking at: no server is asked.
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                await self?.checkDue()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func jobs(of project: Project.ID?) -> [ServerJob] { jobs.filter { $0.projectID == project } }

    private func host(of job: ServerJob) -> SSHHost { SSHHost(host: job.server, login: job.login, vault: KeychainVault()) }

    func inspectRelease(_ draft: ServerJob) async throws -> ServerJob {
        let prepared = try await GitLabReleases.prepare(draft, on: host(of: draft))
        try await verify(prepared) { _ in }
        var summary = prepared
        summary.deploy = ""
        return summary
    }

    func verify(_ job: ServerJob, report: (JobPreflight) -> Void) async throws {
        let result = try await UnattendedJobs.preflight(job.unattended, access: job.preflight, on: host(of: job))
        report(result)
        if let failed = result.failed { throw HostFailure(String(localized: "Preflight failed: \(failed.title)")) }
    }

    func schedule(_ job: ServerJob, report onCheck: @MainActor @Sendable (JobPreflight) -> Void = { _ in }) async -> String? {
        guard let store else { return String(localized: "The server job store is unavailable.") }
        guard busy.insert(job.id).inserted else { return String(localized: "This job is busy.") }
        var job = job
        defer { busy.remove(job.id) }
        do {
            if job.timing == .immediate { job.runAt = .now }
            job = try await GitLabReleases.prepare(job, on: host(of: job))
            try await verify(job, report: onCheck)
            let execution = job.unattended
            if job.release != nil { job.deploy = "" }
            try store.reserve(job)
            return await install(execution, job: job, store: store)
        } catch { return error.localizedDescription }
    }

    private func install(_ execution: UnattendedJob, job original: ServerJob, store: ServerJobStore) async -> String? {
        var job = original
        do {
            let allowed = job.release == nil ? Set(JobScheduler.allCases) : GitLabReleases.schedulers
            let scheduler = try await UnattendedJobs.install(execution, on: host(of: job), allowed: allowed)
            job.scheduler = scheduler.rawValue
            job.state = UnattendedJobState.scheduled.rawValue
            job.startedAt = nil
            job.finishedAt = nil
            job.log = ""
            job.problem = nil
            job.checkedAt = .now
            try store.save(job)
            return nil
        } catch {
            // SSH may have installed the job before the reply was lost.
            job.state = "scheduling"
            job.problem = error.localizedDescription
            do { try store.save(job) } catch { report(error) }
            return error.localizedDescription
        }
    }

    /// Reconcile unconfirmed submissions immediately. Confirmed jobs wait for their run time.
    func checkDue(now: Date = .now) async {
        for job in jobs where job.state == "scheduling" || (job.canCheck && !job.isOver && job.runAt <= now) {
            await check(job)
        }
    }

    /// Reads from the server where the job is, and tells the user when it has just ended.
    func check(_ job: ServerJob) async {
        guard job.canCheck, !busy.contains(job.id) else { return }
        busy.insert(job.id)
        defer { busy.remove(job.id) }
        await refresh(job)
    }

    private func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    private func refresh(_ original: ServerJob) async {
        var job = original
        let before = job.jobState
        do {
            let status = try await UnattendedJobs.status(of: job.unattended, on: host(of: job))
            job.scheduler = status.scheduler?.rawValue ?? job.scheduler
            if job.scheduler == nil && status.state == .scheduled {
                job.problem = String(localized: "The server has not confirmed the schedule.")
                job.checkedAt = .now
                try store?.save(job)
                return
            }
            job.state = status.state.rawValue
            job.startedAt = status.startedAt
            job.finishedAt = status.finishedAt
            job.log = status.log
            job.problem = nil
        } catch {
            job.problem = error.localizedDescription
        }
        job.checkedAt = .now
        do { try store?.save(job) } catch { report(error); return }
        if let state = job.jobState, state.isFinal, state != .cancelled,
           before?.isFinal != true || (job.repeats && job.finishedAt != original.finishedAt) {
            Notifier.post(title: job.name, body: "\(job.server): \(state.sentence)", needsYou: state != .succeeded)
        }
    }

    /// Takes a job that hasn't started off its server. Nil when done; else why not.
    func cancel(_ job: ServerJob) async -> String? {
        guard busy.insert(job.id).inserted else { return String(localized: "This job is busy.") }
        var job = job
        defer { busy.remove(job.id) }
        do {
            try await UnattendedJobs.cancel(job.unattended, on: host(of: job))
            job.state = UnattendedJobState.cancelled.rawValue
            job.checkedAt = .now
            try store?.save(job)
            return nil
        } catch {
            await refresh(job)
            return error.localizedDescription
        }
    }

    /// Forgets a job that is over, and clears its folder off the server when the server answers.
    func remove(_ job: ServerJob) {
        guard !busy.contains(job.id), job.isOver || !job.canCheck else { return }
        do { try store?.remove(job.id) } catch { report(error); return }
        guard job.scheduler != nil else { return }
        let host = host(of: job)
        let unattended = job.unattended
        Task.detached { try? await UnattendedJobs.remove(unattended, on: host) }
    }
}

extension ServerJob {
    var canCheck: Bool { scheduler != nil || state == "scheduling" || (jobState != nil && !isOver) }

    var unattended: UnattendedJob {
        var result = UnattendedJob(id: id, name: name, folder: folder, runAt: runAt, deploy: deploy, check: check, rollback: rollback,
                      checkTries: checkTries, checkWait: checkWait, limitMinutes: limitMinutes)
        result.isRelease = release != nil
        result.timing = timing
        result.credentialFile = credentialFile
        return result
    }

    /// Nil for a job not on its server yet.
    var jobState: UnattendedJobState? { UnattendedJobState(rawValue: state) }
    var jobScheduler: JobScheduler? { scheduler.flatMap(JobScheduler.init(rawValue:)) }
    /// Nothing more will happen to it on the server.
    var repeats: Bool { timing?.repeats == true }
    var isOver: Bool { repeats ? jobState == .cancelled || jobState == .missed : jobState?.isFinal ?? false }

    /// The same commands for another time: tomorrow at the same hour, not on any server yet.
    func again(now: Date = .now) -> ServerJob {
        var next = Calendar.current.date(bySettingHour: Calendar.current.component(.hour, from: runAt), minute: Calendar.current.component(.minute, from: runAt), second: 0, of: now) ?? now
        if next <= now { next = Calendar.current.date(byAdding: .day, value: 1, to: next) ?? next }
        var copy = ServerJob(name: name, projectID: projectID, server: server, login: login, folder: folder, runAt: next, deploy: deploy, check: check,
                         rollback: rollback, checkTries: checkTries, checkWait: checkWait, limitMinutes: limitMinutes, preflight: preflight)
        if let release { copy.release = GitLabRelease(profile: release.profile, provider: release.provider) }
        copy.timing = timing
        copy.credentialFile = credentialFile
        return copy
    }
}

extension UnattendedJobState {
    var title: String {
        switch self {
        case .scheduled: String(localized: "Scheduled")
        case .running: String(localized: "Running")
        case .rollingBack: String(localized: "Rolling back")
        case .succeeded: String(localized: "Completed")
        case .rolledBack: String(localized: "Rolled back")
        case .rollbackFailed: String(localized: "Rollback failed")
        case .needsAttention: String(localized: "Needs attention")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case .missed: String(localized: "Didn’t start")
        }
    }

    /// What happened, in a sentence: for the notification and the Feed.
    var sentence: String {
        switch self {
        case .scheduled: String(localized: "waits for its time.")
        case .running: String(localized: "is running.")
        case .rollingBack: String(localized: "failed and is going back to the last version.")
        case .succeeded: String(localized: "completed the job successfully.")
        case .rolledBack: String(localized: "failed; the last version is back and passes the check.")
        case .rollbackFailed: String(localized: "failed, and so did going back: the server needs you.")
        case .failed: String(localized: "failed. See the server log.")
        case .needsAttention: String(localized: "needs manual verification. Check the CI run before retrying.")
        case .cancelled: String(localized: "was cancelled.")
        case .missed: String(localized: "didn’t start at its time: the server was off, or what was to start it was lost.")
        }
    }
}

extension JobScheduler {
    /// How the server starts the job, and what that means for a restart.
    var note: String {
        switch self {
        case .systemd: String(localized: "A systemd timer of the user: kept through a restart of the server.")
        case .launchd: String(localized: "A launchd agent: runs while the user is signed in to that Mac.")
        case .at: String(localized: "The at queue: kept through a restart of the server.")
        case .background: String(localized: "A waiting process: lost if the server restarts before the time.")
        }
    }
}

extension TaskWorkspace {
    /// `schedule_server_job` for a task's agent, when there is an SSH server to hand a job to; not on an
    /// automation's run.
    func serverJobTools(for taskID: ProjectTask.ID) -> [any AgentKit.Tool] {
        guard let hub, let jobs = AppDelegate.current?.serverJobs, let task = task(taskID) else { return [] }
        if case .automation = task.source { return [] }
        let entries = ServersModel().servers(projects: hub.projects()).filter { $0.name != ServerBrowser.thisMac }
        guard !entries.isEmpty else { return [] }
        let logins = Dictionary(entries.map { ($0.name, $0.login) }, uniquingKeysWith: { first, _ in first })
        let own: String? = if case .ssh(let host, _) = project.environment { host } else { nil }
        let projectID = project.id
        return [ServerJobTool(servers: entries.map(\.name), defaultServer: own) { request in
            var job = ServerJob(name: request.name, projectID: projectID, server: request.server, login: logins[request.server] ?? nil, folder: request.folder,
                                runAt: request.runAt, deploy: request.deploy, check: request.check, rollback: request.rollback, preflight: request.preflight)
            job.release = request.release
            job.timing = request.timing
            if let problem = await jobs.schedule(job) { throw HostFailure(problem) }
            let how = await jobs.jobs.first { $0.id == job.id }?.jobScheduler?.note ?? ""
            let access = request.release != nil ? "Release verified. CI launch permissions are confirmed only at launch." :
                (request.preflight.isEmpty ? "Release permissions were not verified." : "The supplied access check passed.")
            let when = request.timing == .immediate ? "once now" : request.timing?.calendarExpression(first: request.runAt) ?? request.runAt.formatted()
            return "Submitted to \(request.server): \(when). \(how) \(access) Results appear in the Feed and Automations."
        }]
    }
}
