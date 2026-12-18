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

    /// Puts the job on its server to start at its time. Nil when it is there; else why it isn't.
    func schedule(_ job: ServerJob) async -> String? {
        guard let store else { return String(localized: "The server job store is unavailable.") }
        guard busy.insert(job.id).inserted else { return String(localized: "This job is busy.") }
        var job = job
        defer { busy.remove(job.id) }
        do {
            try store.reserve(job)
        } catch { return error.localizedDescription }
        do {
            let scheduler = try await UnattendedJobs.install(job.unattended, on: host(of: job))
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
        if let state = job.jobState, state.isFinal, before?.isFinal != true, state != .cancelled {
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
        UnattendedJob(id: id, name: name, folder: folder, runAt: runAt, deploy: deploy, check: check, rollback: rollback,
                      checkTries: checkTries, checkWait: checkWait, limitMinutes: limitMinutes)
    }

    /// Nil for a job not on its server yet.
    var jobState: UnattendedJobState? { UnattendedJobState(rawValue: state) }
    var jobScheduler: JobScheduler? { scheduler.flatMap(JobScheduler.init(rawValue:)) }
    /// Nothing more will happen to it on the server.
    var isOver: Bool { jobState?.isFinal ?? false }

    /// The same commands for another time: tomorrow at the same hour, not on any server yet.
    func again(now: Date = .now) -> ServerJob {
        var next = Calendar.current.date(bySettingHour: Calendar.current.component(.hour, from: runAt), minute: Calendar.current.component(.minute, from: runAt), second: 0, of: now) ?? now
        if next <= now { next = Calendar.current.date(byAdding: .day, value: 1, to: next) ?? next }
        return ServerJob(name: name, projectID: projectID, server: server, login: login, folder: folder, runAt: next, deploy: deploy, check: check,
                         rollback: rollback, checkTries: checkTries, checkWait: checkWait, limitMinutes: limitMinutes)
    }
}

extension UnattendedJobState {
    var title: String {
        switch self {
        case .scheduled: String(localized: "Scheduled")
        case .running: String(localized: "Running")
        case .rollingBack: String(localized: "Rolling back")
        case .succeeded: String(localized: "Deployed")
        case .rolledBack: String(localized: "Rolled back")
        case .rollbackFailed: String(localized: "Rollback failed")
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
        case .succeeded: String(localized: "deployed, and the check passed.")
        case .rolledBack: String(localized: "failed; the last version is back and passes the check.")
        case .rollbackFailed: String(localized: "failed, and so did going back: the server needs you.")
        case .failed: String(localized: "failed; there was no way back given.")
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
    /// automation's run, which only looks.
    func serverJobTools(for taskID: ProjectTask.ID) -> [any AgentKit.Tool] {
        guard let hub, let jobs = AppDelegate.current?.serverJobs, let task = task(taskID) else { return [] }
        if case .automation = task.source { return [] }
        let entries = ServersModel().servers(projects: hub.projects()).filter { $0.name != ServerBrowser.thisMac }
        guard !entries.isEmpty else { return [] }
        let logins = Dictionary(entries.map { ($0.name, $0.login) }, uniquingKeysWith: { first, _ in first })
        let own: String? = if case .ssh(let host, _) = project.environment { host } else { nil }
        let projectID = project.id
        return [ServerJobTool(servers: entries.map(\.name), defaultServer: own) { request in
            let job = ServerJob(name: request.name, projectID: projectID, server: request.server, login: logins[request.server] ?? nil, folder: request.folder,
                                runAt: request.runAt, deploy: request.deploy, check: request.check, rollback: request.rollback)
            if let problem = await jobs.schedule(job) { throw HostFailure(problem) }
            let how = await jobs.jobs.first { $0.id == job.id }?.jobScheduler?.note ?? ""
            return "It is on \(request.server), to start \(request.runAt.formatted(date: .abbreviated, time: .shortened)). \(how) The outcome shows in the Feed and under the project's Automations when AI Studio is next open."
        }]
    }
}
