import Foundation
import Orchestration
import Store

extension TaskWorkspace {
    var assignmentTemplateKey: String { "CascadeAssignment." + project.id.uuidString }

    func cascade(for id: UUID) -> TaskCascade? {
        cascades[id] ?? cascades.values.first { run in run.active && run.paths.contains { $0.id == id } }
    }

    func canRun(_ plan: CascadePlan) -> Bool {
        let roles = Set(agents.map(\.id))
        if let lead = plan.main.last?.deliveryLead {
            guard lead == leadID, Set(["dev", "review", "devops", lead]).isSubset(of: roles) else { return false }
        }
        return (plan.branches.flatMap(\.steps) + plan.main).allSatisfy { roles.contains($0.agent) }
    }

    func delivery(for id: UUID) -> DeliveryCycle? {
        guard let run = cascades[id], run.active else { return nil }
        return run.paths.last?.delivery
    }

    func deliveryMerged(_ link: TaskReviewLink, task: ProjectTask) {
        guard var run = cascades[task.id], run.merged(link), persistCascade(run) else { return }
        advanceCascade(root: run.root, task: run.root)
    }

    func retryStage(_ snapshot: TaskCascade, path: TaskCascade.Path) {
        guard var run = cascades[snapshot.root], run == snapshot, run.requestRetry(path.id),
              persistCascade(run) else { return }
        advanceCascade(root: run.root, task: path.id, approved: true)
    }

    func acceptStage(_ snapshot: TaskCascade, path: TaskCascade.Path) {
        guard var run = cascades[snapshot.root], run == snapshot, path.pendingAnswer != nil, let task = try? store?.task(path.id),
              !task.status.putsAside, task.status != .done, !isWorking(path.id),
              run.accept(path.id), persistCascade(run) else { return }
        if run.active {
            let next = run.ready(path.id) ? path.id : run.root
            if run.ready(next) { advanceCascade(root: run.root, task: next) }
        }
    }

    func restoreCascades() {
        guard store != nil, let saved = perform({ try $0.cascades(project: project.id) }) else { return }
        for var run in saved {
            cascades[run.root] = run
            guard run.active else { continue }
            // Never replay a possibly side-effecting operation after a crash.
            for path in run.paths where path.token != nil { run.interrupt(path.id) }
            if run != cascades[run.root] { _ = persistCascade(run) }
        }
    }

    private func persistCascade(_ run: TaskCascade) -> Bool {
        guard let old = cascades[run.root], old.id == run.id,
              perform({ try $0.saveCascade(run, replacing: old.revision) }) != nil else { return false }
        cascades[run.root] = run
        return true
    }

    @discardableResult
    func startCascade(_ plan: CascadePlan, on id: UUID, assignment: String? = nil) -> Bool {
        guard cascade(for: id)?.active != true, canRun(plan),
              let goal = try? store?.task(id), !isWorking(id), !session(for: goal).canStop,
              session(for: goal).delegationRefusal() == nil
        else {
            errorMessage = String(localized: "Automatic handoff stopped. Check the task and available agents.")
            return false
        }
        guard let run = perform({ try $0.startCascade(plan, on: id, assignment: assignment) }) else {
            if let children = try? store?.subtasks(of: id), children.contains(where: { $0.status != .done }) {
                errorMessage = String(localized: "Complete open subtasks before starting a new cascade.")
            }
            return false
        }
        cascades[id] = run
        setStatus(.running, of: goal, inTracker: false)
        for path in run.paths where run.ready(path.id) { advanceCascade(root: id, task: path.id) }
        return true
    }

    func advanceCascade(root: UUID, task id: UUID, approved: Bool = false) {
        guard var run = cascades[root], run.ready(id),
              let path = run.paths.first(where: { $0.id == id }), let role = path.worker,
              let current = try? store?.task(id), let goal = try? store?.task(root),
              goal.projectID == project.id, current.projectID == project.id,
              id == root || current.parentID == root, goal.status != .done, current.status != .done else { return }
        let worker = session(for: current)
        if let parent = goal.parentID {
            guard let owner = try? store?.task(parent), owner.status != .done, !owner.status.putsAside,
                  owner.assignee == goal.createdByLead, isLead(owner.assignee) else { return }
        }
        if approved && worker.queuePaused && worker.queued.isEmpty && worker.reports.isEmpty { worker.queuePaused = false }
        guard !goal.status.putsAside, !worker.canStop, !worker.isMakingOwnCopy,
              worker.queued.isEmpty, worker.reports.isEmpty, !worker.queuePaused,
              !UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goal.parentID ?? root)),
              let agent = agents.first(where: { $0.id == role }) else {
            errorMessage = String(localized: "Automatic handoff stopped. Check the task and available agents.")
            return
        }
        if let link = path.delivery?.link, mcp.servers.filter(link.matches).count != 1 {
            errorMessage = String(localized: "Configure one built-in Git server with a matching host to review here.")
            waitForCascadeInput(run)
            return
        }
        guard let prompt = run.claim(id, approved: approved) else {
            setStatus(.waiting, of: current, inTracker: false)
            waitForCascadeInput(run)
            return
        }
        guard persistCascade(run) else { return }
        if goal.status != .running { setStatus(.running, of: goal, inTracker: false) }
        handOff(current, to: agent, note: prompt, byAgent: true)
        if !worker.isRunning && !worker.isMakingOwnCopy { interruptCascade(id) }
    }

    func interruptCascade(_ id: UUID) {
        guard var run = cascade(for: id), run.active else { return }
        run.interrupt(id)
        guard run != cascades[run.root], persistCascade(run) else { return }
        if let task = try? store?.task(id), task.status == .running {
            setStatus(.waiting, of: task, inTracker: false)
        }
        waitForCascadeInput(run)
    }

    private func waitForCascadeInput(_ run: TaskCascade) {
        guard run.active, run.paths.allSatisfy({ $0.token == nil }),
              let goal = try? store?.task(run.root), goal.status == .running else { return }
        setStatus(.waiting, of: goal, inTracker: false)
    }

    func stopCascade(_ id: UUID) {
        guard var run = cascade(for: id), run.active else { return }
        let working = run.paths.filter { $0.token != nil }
        run.stop()
        guard persistCascade(run) else { return }
        for path in working {
            sessions[path.id]?.pendingHandOff = nil
            sessions[path.id]?.stopByUser()
            if let task = try? store?.task(path.id), task.status == .running {
                setStatus(.waiting, of: task, inTracker: false)
            }
        }
        if let goal = try? store?.task(run.root), goal.status == .running {
            setStatus(.waiting, of: goal, inTracker: false)
        }
    }

    func completeCascade(_ id: UUID, turn: AgentSession.Turn, clean: Bool) -> Bool {
        guard var run = cascade(for: id), run.active else { return false }
        let safe = delivery(for: id) == nil || (sessions[id]?.worksInBackground != true && (try? store?.task(id))?.status == .running)
        guard run.receive(id, agent: turn.agentID, prompt: turn.question, answer: turn.transcript.text, clean: clean && safe) else {
            // A manual message while paused is not a completed stage or a report to the lead.
            if let task = try? store?.task(id), task.status == .running, !isWorking(id) {
                setStatus(.waiting, of: task, inTracker: false)
            }
            return true
        }
        sessions[id]?.pendingHandOff = nil
        guard persistCascade(run) else { return true }
        // The last delegated turn goes through submitForReview and the durable lead report queue.
        if !run.active && run.assignment != nil { return false }
        let root = run.root
        if let task = try? store?.task(id), task.status == .running {
            setStatus(.waiting, of: task, inTracker: false)
        }
        guard run.active else { return true }
        let next = run.ready(id) ? id : root
        if run.ready(next) {
            Task { [weak self] in
                await Task.yield()
                guard let self, self.cascades[root]?.id == run.id else { return }
                self.advanceCascade(root: root, task: next)
            }
        } else { waitForCascadeInput(run) }
        return true
    }
}

#if DEBUG
extension TaskWorkspace {
    func exerciseCascade() async {
        guard let goal = create(title: "Cascade check", details: "") else { return }
        setSolo(false, goal: goal.id, keeping: goal.id)
        var plan = CascadePlan(name: "Check", main: [.init("lead", "Verify")])
        plan.branches = ["API", "UI"].map { .init($0, steps: [.init("dev", "Implement"), .init("review", "Review")]) }
        guard startCascade(plan, on: goal.id) else { soakReport(errorMessage ?? "Cannot start"); return }
        for _ in 0..<100 where cascades[goal.id]?.active == true {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let run = cascades[goal.id], run.events.count == 5, run.paths.allSatisfy(\.done),
              let saved = try? store?.cascades(project: project.id), saved.contains(run),
              (try? store?.task(goal.id))?.status == .waiting else {
            soakReport("Cascade failed: \(String(describing: cascades[goal.id]))")
            return
        }
        // The lead must receive one final report, with no intermediate dev turn in its queue.
        guard let store, let owner = create(title: "Assignment check", details: "") else { return }
        setSolo(false, goal: owner.id, keeping: owner.id)
        setStatus(.running, of: owner, inTracker: false)
        let lead = session(for: owner)
        var child = ProjectTask(projectID: project.id, title: "Check API", parentID: owner.id)
        child.createdByLead = "lead"
        let sequence = CascadePlan(name: "Review", main: plan.branches[0].steps)
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: assignmentTemplateKey)
        defer { defaults.set(previous, forKey: assignmentTemplateKey) }
        defaults.set(sequence.name, forKey: assignmentTemplateKey)
        do {
            try store.saveTemplate(sequence, project: project.id)
            try store.add(child)
            if let failure = dispatch(child.id, to: "dev", note: "Check pagination") {
                soakReport(failure)
                return
            }
            for _ in 0..<100 where lead.turns.isEmpty || lead.isRunning {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let delegated = cascades[child.id], delegated.events.count == 2, !delegated.active,
                  try store.task(child.id)?.status == .review,
                  lead.turns.count == 1, lead.turns.first?.question.contains("Report: @review") == true else {
                soakReport("Report failed: \(String(describing: cascades[child.id])) / \(lead.turns.map(\.question))")
                return
            }
        } catch { soakReport(error.localizedDescription); return }
        soakReport("cascade passed")
    }
}
#endif
