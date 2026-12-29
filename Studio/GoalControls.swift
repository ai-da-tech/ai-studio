import Foundation
import Observation
import Orchestration
import Store

@MainActor @Observable
final class GoalControls {
    private let key: String
    var queue: GoalQueue {
        didSet {
            if let data = try? JSONEncoder().encode(queue) { UserDefaults.standard.set(data, forKey: key) }
        }
    }
    var paused: Bool
    var decisions: [String] = []
    private var reasons: [UUID: String] = [:]

    init(goal: UUID) {
        key = "goal.queue." + goal.uuidString
        let saved = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(GoalQueue.self, from: $0) }
        queue = saved ?? GoalQueue()
        paused = saved?.requests.isEmpty == false
    }

    private func record(_ task: ProjectTask, _ reason: String) {
        guard reasons[task.id] != reason else { return }
        reasons[task.id] = reason
        decisions.insert(Date.now.formatted(date: .omitted, time: .standard) + " · " + task.title + " · " + reason, at: 0)
        if decisions.count > 100 { decisions.removeLast() }
    }

    var stopAtLimit = false
    var stopped = false
    @ObservationIgnored private var monitor: Task<Void, Never>?

    func update(_ workspace: TaskWorkspace, goal: UUID) {
        monitor?.cancel()
        if !queue.autoStart { queue.requests.removeAll() }
        guard stopAtLimit || (!paused && queue.hasReadyRequests) else { return }
        monitor = Task { [weak workspace, weak self] in
            while !Task.isCancelled {
                do {
                    guard let self, let workspace else { return }
                    do {
                        try await self.check(workspace, goal: goal)
                    } catch {
                        workspace.errorMessage = error.localizedDescription
                    }
                    guard self.stopAtLimit || (!self.paused && self.queue.hasReadyRequests) else { return }
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func check(_ workspace: TaskWorkspace, goal id: UUID) async throws {
        guard let store = workspace.store, let goal = try store.task(id), goal.status != .done else {
            queue.requests.removeAll()
            stopAtLimit = false
            return
        }
        let defaults = UserDefaults.standard
        if stopAtLimit {
            let limit = defaults.integer(forKey: "goal.tokens." + id.uuidString)
            let minutes = defaults.integer(forKey: "goal.minutes." + id.uuidString)
            guard limit == 0 || workspace.usage != nil else { throw CocoaError(.fileReadUnknown) }
            let tokens = limit > 0 ? try workspace.usage?.spend(inTaskTree: id).reduce(0) { $0 + $1.tokens } ?? 0 : 0
            if GoalAutomation.reached(tokens: tokens, minutes: GoalOverview.elapsedMinutes(goal, now: .now),
                                      tokenLimit: limit, minuteLimit: minutes) {
                let family = [goal] + (try store.allSubtasks(of: id))
                stopped = true
                stopAtLimit = false
                queue.requests.removeAll()
                for item in family {
                    workspace.stopCascade(item.id)
                    guard let session = workspace.sessions[item.id] else { continue }
                    session.holdAutomaticTurns()
                    if session.canStop { session.stopByUser() }
                    if item.status == .running { workspace.setStatus(.waiting, of: item, inTracker: false) }
                }
                return
            }
        }
        guard !paused, queue.hasReadyRequests else { return }
        guard !defaults.bool(forKey: TaskExecution.soloKey(id)), !goal.status.putsAside,
              workspace.cascade(for: id)?.active != true else { queue.requests.removeAll(); return }
        let project = goal.projectID
        let (tasks, overview) = try await Task.detached(priority: .utility) {
            let tasks = try store.tasks(in: project)
            return (tasks, try GoalOverview(tasks: tasks, links: store.projectDependencies(project), records: []))
        }.value
        guard !Task.isCancelled, !paused, queue.autoStart, !defaults.bool(forKey: TaskExecution.soloKey(id)),
              let current = try store.task(id), current == goal, workspace.cascade(for: id)?.active != true else { return }
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        var load = GoalOverview.loadByAgent(tasks)
        var running = tasks.count { $0.status == .running }
        for (taskID, session) in workspace.sessions where session.isRunning && byID[taskID]?.status != .running {
            load[session.agent.id, default: 0] += 1
            running += 1
        }
        let available = Set(workspace.agents.map(\.id))
        let projectLimit = defaults.integer(forKey: "queue.project." + project.uuidString)
        let agentLimit = defaults.integer(forKey: "queue.agent." + project.uuidString)
        for child in queue.ordered {
            guard let task = byID[child], GoalAutomation.eligible(task, under: goal),
                  workspace.cascade(for: child)?.active != true else { queue.requests[child] = nil; continue }
            if overview.blockers[child] != nil {
                record(task, String(localized: "Waiting for prerequisites"))
                continue
            }
            guard let agent = queue.candidate(child, available: available, load: load, running: running,
                                              projectLimit: projectLimit, agentLimit: agentLimit) else {
                record(task, String(localized: "Waiting for an eligible agent or capacity"))
                continue
            }
            let worker = workspace.session(for: task)
            guard !worker.canStop, !worker.queuePaused, worker.queued.isEmpty, worker.reports.isEmpty else {
                record(task, String(localized: "Session busy or paused"))
                continue
            }
            guard try store.task(child) == task, try store.prerequisitesComplete(child) else { continue }
            let error = workspace.dispatch(child, to: agent, note: task.title)
            let accepted = error == nil && (workspace.cascade(for: child)?.active == true ||
                (try? store.task(child))?.assignee == agent)
            queue.finish(child, accepted: accepted)
            if accepted {
                record(task, "@" + agent + " · " + String(localized: "Running before assignment") + " " + String(load[agent, default: 0]))
                load[agent, default: 0] += 1
                running += 1
            } else {
                let reason = error ?? workspace.errorMessage ?? String(localized: "Assignment failed")
                record(task, reason)
                workspace.errorMessage = reason
            }
        }
    }
}
