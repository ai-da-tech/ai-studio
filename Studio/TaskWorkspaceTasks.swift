import AppKit
import AgentClients
import AgentKit
import Browsing
import BuiltinTools
import Debugging
import Environments
import Foundation
import MCPKit
import Observation
import Orchestration
import Secrets
import Running
import Store
import TaskSources

// A project's tasks and agents: AI Studio's, not the editor's (AI Studio Code has none).
extension TaskWorkspace {
    /// The project's browser, made on first use; it reaches the web from where the project lives.
    var browser: BrowserPage {
        if let browserPage { return browserPage }
        let page = BrowserPage(name: project.name, host: ProjectHosts.host(for: project), folders: ProjectHosts.folders(of: project))
        browserPage = page
        return page
    }

    /// The project's agents: its team, coordinator first; or the built-in ones it picked, in the order AI Studio
    /// lists them; `@default` when it has none.
    var agents: [AgentProfile] { Self.agents(of: project) }

    static func agents(of project: Project) -> [AgentProfile] {
        if !project.team.isEmpty { return ProjectTeam.profiles(project.team) }
        let ids = Set(project.agentIDs.map(ExternalAgents.current))
        let chosen = StudioAgents.profiles(selected: ids)
        return chosen.isEmpty ? [.general] : chosen
    }

    /// The project's one lead: its team's, or the built-in `@lead` when the project has it. It plans first, splits
    /// big tasks among the others and gets their reports.
    var leadID: String? {
        if let lead = project.team.first(where: \.isCoordinator) { return lead.handle }
        return agents.contains { $0.id == "lead" } ? "lead" : nil
    }

    func initialAgent(assigned: String? = nil) -> AgentProfile {
        let profiles = agents
        let preferred = ProjectTask.initialAgent(available: profiles.map(\.id), coordinator: leadID, assigned: assigned)
        return profiles.first { $0.id == preferred } ?? .general
    }

    func isLead(_ agentID: String?) -> Bool {
        agentID != nil && agentID == leadID
    }

    func task(_ id: ProjectTask.ID) -> ProjectTask? {
        // Read through `tasks`, so a view asking is redrawn when the list changes.
        _ = tasks.isEmpty
        return tasksByID[id]
    }

    @discardableResult
    /// A new task, or with `parent` a subtask of that one; any task can have subtasks, at any depth.
    func create(title: String, details: String, source: TaskSource = .user, parent: ProjectTask.ID? = nil, files: [URL] = []) -> ProjectTask? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let assignee = parent == nil && source == .user ? initialAgent().id : nil
        let task = ProjectTask(projectID: project.id, title: title, details: details.trimmingCharacters(in: .whitespacesAndNewlines), source: source, assignee: assignee, parentID: parent)
        if parent == nil, source == .user { TaskExecution.initialize(task.id) }
        guard !files.isEmpty, let store else { return perform { try $0.add(task) } }
        var saved: ProjectTask?
        guard TaskAttachments.set(files, of: task.id, commit: { saved = try store.add(task) }) else { return nil }
        return saved
    }

    /// A task's subtasks, oldest first.
    func subtasks(of id: ProjectTask.ID) -> [ProjectTask] {
        _ = tasks.isEmpty
        return tasksByParent[id] ?? []
    }

    /// How a team member runs: its own provider and model (Settings' when it names none), its tools, its price;
    /// only the coordinator consults the others. Built-in agents run as Settings say.
    func policy(for agent: AgentProfile) -> AgentPolicy {
        Self.policy(for: agent, in: project)
    }

    static func policy(for agent: AgentProfile, in project: Project) -> AgentPolicy {
        guard let member = project.team.first(where: { $0.handle == agent.id }) else { return .standard(agent, project: project.engines[agent.id]) }
        // A team's member is the project's own: its engine, else that of the agent with its handle, else Settings'.
        var rules = AgentPolicy.standard(agent)
        rules.take(AgentEngine.resolve([(.project, AgentEngine(provider: member.provider, model: member.model, effort: member.effort ?? "")),
                                        (.agent, ProviderSettings.agentEngine(agent.id))],
                                       common: ProviderSettings.commonEngine))
        rules.tools = member.tools
        rules.summary = member.whenToCall
        rules.canConsult = member.isCoordinator
        rules.isPaid = member.tier == .paid
        rules.dailyLimit = member.dailyLimit
        return rules
    }

    /// Sets the project's engines for several built-in agents at once, as a preset does; an empty map clears them all.
    func setEngines(_ engines: [String: AgentEngine]) {
        var changed = project
        changed.engines = engines.filter { !$0.value.isEmpty }
        if saveProject?(changed) ?? true { project = changed }
    }

    /// Sets the project's engine for a built-in agent; nil goes back to the agent's own.
    func setEngine(_ engine: AgentEngine?, for agentID: String) {
        var changed = project
        changed.engines[agentID] = engine.flatMap { $0.isEmpty ? nil : $0 }
        if saveProject?(changed) ?? true { project = changed }
    }

    /// A team member changed outside Edit Project — its model or effort from the chat's menu — saved with the project.
    func changeTeamMember(_ member: ProjectAgent) {
        guard let index = project.team.firstIndex(where: { $0.id == member.id }) else { return }
        var changed = project
        changed.team[index] = member
        if saveProject?(changed) ?? true { project = changed }
    }

    /// The project's rules with those of the packs it links under them: what its agents and Commit & Pull Request go by.
    var rules: ProjectRules { PackLibrary.shared.rules(of: project) }

    /// The project changed outside Edit Project — a rules template, a role's skill or a team template given to it from
    /// Library — saved the way Edit Project saves it.
    func changeProject(_ change: (inout Project) -> Void) {
        var changed = project
        change(&changed)
        changed.roleSkills = changed.roleSkills.filter { $0.value.isOverridden }
        if saveProject?(changed) ?? true { project = changed }
    }

    /// What a task took, by agent and model.
    func spend(of taskID: ProjectTask.ID) -> [AgentSpend] {
        _ = spendVersion
        return (try? usage?.spend(ofTask: taskID)) ?? []
    }

    func report(for task: ProjectTask) throws -> ([ProjectTask], [UsageRecord], Int) {
        _ = spendVersion
        let all = [task] + (try store?.allSubtasks(of: task.id) ?? [])
        let ids = all.map(\.id)
        return (all, try usage?.records(ofTasks: ids) ?? [], try store?.answerCount(in: ids) ?? 0)
    }

    /// The tasks under a goal, at every level, each after its parent; read straight, not through `perform`, which
    /// changes what views watch.
    func subtaskTree(of taskID: ProjectTask.ID) -> [ProjectTask] {
        (try? store?.allSubtasks(of: taskID)) ?? []
    }


    /// The first reply before any follow-up questions, for the feed.
    func automationAnswer(of id: ProjectTask.ID) -> String? {
        let entries = (perform { try $0.entries(of: id) }) ?? []
        for entry in entries {
            if case .turn(_, _, let answer, _, let error, _) = entry.kind { return error.map { "⚠︎ " + $0 } ?? answer }
        }
        return nil
    }

    func rename(_ task: ProjectTask, to title: String, details: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        perform { try $0.rename(task.id, title: title, details: details) }
    }

    /// The user opened the task: a queued one is in review from then on — looked at, nobody on it yet. Only here:
    /// the tracker isn't told, its review being another thing.
    func looked(at id: ProjectTask.ID) {
        guard let task = task(id), task.status == .queued, sessions[id]?.isRunning != true else { return }
        perform { try $0.transition(.review, of: id, origin: .opened) }
    }

    func setStatus(_ status: TaskStatus, of task: ProjectTask, inTracker: Bool = true) {
        do {
            try applyStatus(status, of: task, origin: .user, inTracker: inTracker)
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    /// Stop sessions and update trackers only after the whole change has committed.
    private func applyStatus(_ status: TaskStatus, of task: ProjectTask, origin: TaskStore.StatusOrigin, inTracker: Bool) throws {
        guard let store else { throw HostFailure(String(localized: "AI Studio’s database isn’t open, so tasks can’t be kept.")) }
        let active = status.putsAside ? Set(sessions.compactMap { id, session in
            session.canStop ? id : nil
        }) : []
        guard let result = try store.transition(status, of: task.id, origin: origin, activeSessions: active) else { return }
        if status == .done {
            stopCascade(task.id)
            deliveryCycles[task.id] = nil
            Task { await releaseOwnCopy(task.id) }
        }
        statusChanges[task.id, default: 0] += 1
        if inTracker { pushStatus(status, of: task) }
        closedWithGoal(result.closed, inTracker: inTracker)
        if status.putsAside {
            putAside(task.id)
            for child in result.paused {
                putAside(child.id)
                statusChanges[child.id, default: 0] += 1
                if inTracker { pushStatus(.queued, of: child) }
            }
        }
    }

    /// A task put aside — queued or in review, by the user or by a lead — stops its agent at once, with what it had
    /// queued; tasks under it at work are put aside with it. A pause that only changed the status let @dev go on to
    /// the end and @lead hear of it (the user, 2026-12-17: "it must stop at once").
    private func putAside(_ taskID: ProjectTask.ID) {
        stopCascade(taskID)
        deliveryCycles[taskID] = nil
        if let session = sessions[taskID] {
            // What the agent hadn't read yet goes with what was queued: a stop sends it on as the next turn.
            if let last = session.turns.indices.last {
                for left in session.pendingInterjections { session.turns[last].added.discard(left.id) }
            }
            session.pendingInterjections.removeAll()
            session.queued.removeAll()
            // Its subagents and workflows too: a turn over with them still at work is a task at work.
            if session.canStop { session.stop() }
        }
        sessions[taskID]?.reports = []
        perform { try $0.saveQueuedWork(nil, for: taskID) }
    }

    /// The tasks a done one closed under it: their agents stop — a report of one would start the goal's lead again —
    /// their own copies go, and their trackers' items move as their own Done would move them.
    func closedWithGoal(_ subtasks: [ProjectTask], inTracker: Bool = true) {
        for subtask in subtasks {
            putAside(subtask.id)
            Task { await releaseOwnCopy(subtask.id) }
            statusChanges[subtask.id, default: 0] += 1
            if inTracker { pushStatus(.done, of: subtask) }
        }
    }

    /// Moves the task's item in its tracker for the new status, in the background; what happened goes to the
    /// task's history, a failure to its source's row.
    func pushStatus(_ status: TaskStatus, of task: ProjectTask) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        guard let origin = origin(of: task) else { return }
        let settings = TrackerSyncSettings.load(for: origin.source.id)
        // Review is the user's own mark here — opened, looked at — not the tracker's code review: it moved Jira's
        // item to review after a report had moved it back to work (the user, 2026-12-14).
        guard settings.isOn, status != .review, TrackerSyncSettings.statuses.contains(status) else { return }
        // Jira and Linear have states of their own: the item moves only to a state named for this status in the
        // source's settings, never to one guessed by its name (the user, 2026-12-14).
        switch origin.source.kind {
        case .jira, .linear, .githubProject, .youTrack, .openProject, .redmine:
            guard let state = settings.states[status], !state.isEmpty else { return }
        default: break
        }
        let vault = vault
        let id = task.id
        let change = statusChanges[id]
        Task {
            // An agent's turn goes running → review and back each time; only a status that holds for the source's
            // time is sent, so the tracker's history and its watchers aren't flooded. A tracker already there takes no step.
            try? await Task.sleep(for: .seconds(settings.settle))
            guard statusChanges[id] == change, let current = self.task(id), current.status == status else { return }
            // The tracker's item is there already, as when it moved there itself.
            if status != .done, TaskSourceReport.isAlready(status, state: current.trackerState, settings: settings) { return }
            if let known = task.trackerState, let latest = current.trackerState, known != latest {
                let message = String(localized: "The tracker status changed while waiting. Review it before syncing again.")
                sourceErrors[origin.source.id] = message
                record(TaskEntry(taskID: id, kind: .trackerDidNotMove(message: message)))
                return
            }
            do {
                if let moved = try await TaskSourceReport.push(status, reference: origin.reference, source: origin.source,
                    settings: settings, expectedState: current.trackerState, stillCurrent: { @MainActor [weak self] in
                        guard let self, self.statusChanges[id] == change, let item = self.task(id) else { return false }
                        return item.status == status && item.trackerState == current.trackerState
                            && TrackerSyncSettings.load(for: origin.source.id) == settings
                    }, vault: vault, mcpServers: project.mcpServers) {
                    record(TaskEntry(taskID: task.id, kind: .movedInTracker(tracker: moved.tracker, state: moved.outcome.name)))
                }
                sourceErrors[origin.source.id] = nil
            } catch {
                sourceErrors[origin.source.id] = error.localizedDescription
                // In the task's history too, where the status changed: the source's row is out of sight.
                record(TaskEntry(taskID: id, kind: .trackerDidNotMove(message: error.localizedDescription)))
            }
        }
    }

    /// Creates an item for the task in the source's tracker — Jira's in the project, of the type and given to the
    /// person chosen — and ties the task to it.
    func createInTracker(_ task: ProjectTask, source: TaskSourceConfig, choices: CreateChoices = CreateChoices()) async throws {
        guard let store else { return }
        try await TaskSourceSync.create(task, in: source, tasks: store, vault: vault, mcpServers: project.mcpServers, choices: choices)
    }

    /// The project's sources a task of its own can be created in.
    var creatingSources: [TaskSourceConfig] {
        project.taskSources.filter { $0.isEnabled && $0.createsItems }
    }

    /// Adds an event to the task's history.
    func record(_ entry: TaskEntry) {
        perform { try $0.append(entry) }
    }

    func remove(_ task: ProjectTask) {
        guard let children = perform({ try $0.allSubtasks(of: task.id) }) else { return }
        if !children.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Delete “\(task.title)” and all subtasks?")
            alert.informativeText = String(localized: "Subtasks affected: \(children.count). Running agents will stop and local task history will be deleted. This cannot be undone.")
            alert.addButton(withTitle: String(localized: "Delete Task")).hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let expected = Set(children.map(\.id))
        guard let result = perform({ try $0.remove(task.id, expectingSubtasks: expected) }) else { return }
        guard let removed = result else {
            errorMessage = String(localized: "The subtasks changed. Review the task and try deleting it again.")
            return
        }
        for item in removed {
            let id = item.id
            statusChanges[id] = nil
            automationTurns.remove(id)
            finishedUnseen.remove(id)
            if trackerNews[id] != nil { trackerNews[id] = nil }
            sessions[id]?.discardConversation()
            sessions[id] = nil
            entries[id] = nil
            TaskAttachments.removeAll(of: id)
        }
        let host = ProjectHosts.host(for: project)
        let homes = MacBuildCopy.homes(for: project)
        Task {
            for item in removed {
                if let own = item.worktree {
                    for (folder, worktree) in own.folders {
                        await TaskWorktrees.remove(worktree, of: folder, branch: own.branch, on: host)
                    }
                }
                for home in homes { await MacBuildCopy.remove(task: "\(item.id)", from: home) }
            }
        }
    }

    /// Starts keeping the task's history in step with the database.
    func watchEntries(of id: ProjectTask.ID) async {
        guard let store else { return }
        historyReaders[id, default: 0] += 1
        defer {
            historyReaders[id, default: 1] -= 1
            if historyReaders[id] == 0 {
                historyReaders[id] = nil
                entries[id] = nil
            }
        }
        do {
            for try await value in store.entryChanges(of: id) {
                guard !Task.isCancelled else { return }
                entries[id] = value
            }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    /// The task's conversation with its agents, made the first time it is asked for.
    /// Whether an agent is working on the task now: its turn is running.
    func isWorking(_ taskID: ProjectTask.ID) -> Bool {
        #if DEBUG
        // `-StudioDemoActivity YES`: running tasks show as worked on, those in review as finished unseen.
        if UserDefaults.standard.bool(forKey: "StudioDemoActivity"), task(taskID)?.status == .running { return true }
        #endif
        return sessions[taskID]?.isRunning == true
    }

    /// Whether its agent finished while the task wasn't open.
    func finishedUnseen(_ taskID: ProjectTask.ID) -> Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemoActivity"), task(taskID)?.status == .waiting, shownTask != taskID { return true }
        #endif
        return finishedUnseen.contains(taskID)
    }

    var branchActivity: [UUID: KanbanSettings.Activity] {
        let working = Set(sessions.compactMap { id, session in
            session.canStop ? id : nil
        })
        let unread = finishedUnseen
        let news = trackerNews
        #if DEBUG
        let demo = UserDefaults.standard.bool(forKey: "StudioDemoActivity")
        #else
        let demo = false
        #endif
        return KanbanSettings.activity(tasks) { task in
            let waiting = task.status == .waiting && (task.assignee != nil || task.trackerState == nil)
            let session = sessions[task.id]
            let request = session?.approval.map { "@\($0.requester) · \(task.title) · \($0.spec.name)" }
            return KanbanSettings.Activity(
                working: working.contains(task.id) || (demo && task.status == .running),
                waiting: waiting,
                finished: unread.contains(task.id) || (demo && waiting && shownTask != task.id),
                news: news[task.id] ?? 0, approval: request,
                failed: waiting && (session?.lastTurnFailed == true || failedTurns.contains(task.id))
            )
        }
    }

    private func inheritsAuto(_ task: ProjectTask) -> Bool {
        TaskBranch.inheritsAuto(task, lookup: { tasksByID[$0] }, choice: { id in
            sessions[id]?.chosenMode.map { $0 == .auto }
        })
    }

    func refreshTaskModes() {
        for (id, session) in sessions {
            session.inheritAuto(tasksByID[id].map(inheritsAuto) ?? false)
        }
    }

    func session(for task: ProjectTask) -> AgentSession {
        if let session = sessions[task.id] { return session }
        // A team's tasks start with its coordinator.
        let agent = initialAgent(assigned: task.assignee)
        let session = AgentSession(agent: agent)
        let taskID = task.id
        session.keptSessionsKey = "task." + task.id.uuidString
        session.releaseCompletedTask = { [weak self, weak session] in
            guard let session, session.external != nil,
                  self?.tasksByID[taskID]?.status.canReleaseAgent(
                    busy: session.canStop,
                    hasQueuedMessages: !session.queued.isEmpty
                  ) == true else { return }
            // The saved session ID survives closing the program, as it does across app launches.
            session.closeExternal()
        }
        session.scope = .project(project.id)
        session.taskModeChanged = { [weak self] in self?.refreshTaskModes() }
        session.inheritAuto(inheritsAuto(task))
        session.permissionEnvironment = { [weak self] in self?.project.environment.kind.rawValue }
        session.baseTools = { [weak self] in self?.hostTools(for: self?.task(task.id) ?? task) ?? BuiltinTools.all() }
        session.workplace = { [weak self] in self?.workplaceText(for: task.id) }
        session.needsOwnCopy = { [weak self] in self?.needsOwnCopy(task.id) ?? false }
        session.makeOwnCopy = { [weak self] in await self?.makeOwnCopy(task.id) }
        session.consultants = { [weak self] in self?.agents ?? [] }
        session.basePolicy = { [weak self] agent in
            guard let self else { return .standard(agent) }
            guard self.project.team.isEmpty, let base = self.project.engines[agent.id],
                  let target = UserDefaults.standard.string(forKey: "ExtendedModel." + task.projectID.uuidString),
                  let extended = self.project.engines[target] else { return self.policy(for: agent) }
            return .standard(agent, project: base.routed(for: self.task(task.id) ?? task, extended: extended))
        }
        session.projectEngine = { [weak self] agentID in self?.project.engines[agentID] }
        session.setProjectEngine = { [weak self] engine, agentID in self?.setEngine(engine, for: agentID) }
        session.projectName = project.name
        session.runsOnThisMac = project.environment.kind == .local
        session.teamMember = { [weak self] handle in self?.project.team.first { $0.handle == handle } }
        session.setTeamMember = { [weak self] member in self?.changeTeamMember(member) }
        let goalID = (try? store?.goalID(for: task)) ?? task.parentID ?? task.id
        session.workAlone = { [weak self] in self?.setSolo(true, goal: goalID, keeping: taskID) }
        session.taskInstructions = {
            let solo = UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goalID))
            return (solo ? TaskExecution.soloNote + " " : "") + TaskExecution.scopeNote
        }
        session.delegationRefusal = { [weak self] in
            guard let self else { return "Task closed." }
            if self.cascade(for: taskID)?.active == true { return "The cascade controls handoffs." }
            if UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goalID)) { return TaskExecution.soloNote }
            return nil
        }
        session.onUsage = { [weak self] agentID, provider, model, tokens, estimated in
            guard let self else { return }
            do {
                try self.usage?.record(UsageRecord(projectID: self.project.id, taskID: task.id, agentID: agentID,
                                                   provider: provider, model: model, inputTokens: tokens.input,
                                                   outputTokens: tokens.output, cachedTokens: tokens.cached,
                                                   cacheWriteTokens: tokens.cacheWrite, estimated: estimated))
            } catch { self.errorMessage = error.localizedDescription }
            self.spendVersion += 1
        }
        session.onHandOff = { [weak self] agent, note in
            guard let self, let current = self.task(task.id) else { return }
            self.handOff(current, to: agent, note: note, byAgent: true)
        }
        session.instructions = { [weak self] in
            guard let self else { return nil }
            let folders = self.folders(for: task.id)
            guard !folders.isEmpty else { return nil }
            return await ProjectInstructions.load(from: ProjectHosts.host(for: self.project), folders: folders)
        }
        session.roleRules = { [weak self] agent in self?.rules.agentRules(for: agent) }
        session.hooks = { [weak self] in
            guard let self, let folder = self.folders(for: task.id).first else { return nil }
            return HookRunner(hooks: self.project.hooks, host: ProjectHosts.host(for: self.project), folder: folder)
        }
        session.skills = { [weak self] handle in
            guard let self else { return [] }
            let folders = self.folders(for: task.id)
            // The project's repositories', then its packs', then this Mac's, then AI Studio's own: the first of a name wins.
            let packs = PackLibrary.shared.skills(for: handle, of: self.project)
            let shared = await Skills.inProject(folders, on: ProjectHosts.host(for: self.project)) + packs.team + Skills.mine() + packs.base
            return Skills.forRole(handle, shared: shared, settings: self.project.roleSkills[handle])
        }
        session.setsSkills = { [weak self] handle in self?.project.roleSkills[handle]?.isOverridden == true }
        session.place = { [weak self] in
            guard let self, let folder = self.folders(for: task.id).first else { return nil }
            return (ProjectHosts.host(for: self.project), folder)
        }
        session.cliPlace = { [weak self] agent, note in
            guard let self else { throw HostFailure("Gone.") }
            return try await self.cliPlace(agent, task: task.id, note: note)
        }
        session.saveJournal = { [weak self] item in
            self?.perform { try $0.saveJournal(item) }
        }
        session.checkpoint = { [weak self, weak session] in
            guard let self, let session, let id = session.journal?.id else { return }
            let trees = await self.checkpoint(taskID)
            guard session.journal?.id == id else { return }
            session.journal?.before = trees
            if let item = session.journal { session.saveJournal(item) }
        }
        session.captureResult = { [weak self, weak session] id in
            guard let self, let session, let item = session.journal, item.id == id,
                  !item.before.isEmpty, !Task.isCancelled else { return }
            let host = ProjectHosts.host(for: self.project)
            var trees: [String: String] = [:]
            for folder in item.before.keys {
                guard !Task.isCancelled, session.journal?.id == id else { return }
                trees[folder] = await Checkpoints.snapshot(folder, on: host)
            }
            if session.journal?.id == id { session.journal?.after = trees }
        }
        session.taskTitle = { [weak self] in self?.task(taskID)?.title ?? "" }
        session.briefing = { [weak self] in
            guard let self, let task = self.task(taskID) else { return nil }
            let leading = self.isLead(task.assignee)
            var briefing = task.briefing(projectName: self.project.name, entries: self.entries[taskID] ?? (try? self.store?.entries(of: taskID)) ?? [],
                                         limit: leading ? 6_000 : 12_000, compactSteps: leading)
            if let lead = self.leadID, task.assignee == lead, !UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goalID)) {
                let children = self.subtasks(of: taskID)
                if !children.isEmpty { briefing += "\n\n" + LeadTools.overview(children) }
                let pending = children.filter {
                    $0.createdByLead == lead && $0.assignee == nil && ($0.status == .queued || $0.status == .review)
                }
                if !pending.isEmpty {
                    briefing += "\n\nYour unassigned subtasks: " + pending.map { LeadTools.shortID($0.id) }.joined(separator: ", ")
                    briefing += ". Check list_tasks. For each one you have completed yourself, call set_status with status done and a result describing the work and verification. Keep unfinished work open."
                }
            }
            if let rules = self.rules.briefing(key: task.source.label, title: task.title, id: task.id) {
                briefing += "\n\n" + rules
            }
            if let vscode = self.vscodeBriefing() { briefing += "\n\n" + vscode }
            guard let files = TaskAttachments.briefing(of: taskID, onThisMac: self.project.environment.kind == .local) else { return briefing }
            return briefing + "\n\n" + files
        }
        if let saved = perform({ try TaskQueue.restore(for: taskID, in: $0) }) {
            session.queuePaused = saved.paused
            session.queued = saved.messages
            session.reports = saved.reports
        }
        session.saveQueue = { [weak self, weak session] in
            guard let self, let session, self.sessions[taskID] === session else { return }
            let state = TaskQueue(messages: session.queued, reports: session.reports, paused: session.queuePaused)
            self.perform { try state.save(for: taskID, in: $0) }
        }
        // A restored queue can resume from Overview before the composer has ever opened.
        session.sendQueued = { [weak self] message in
            self?.ask(message.text, files: message.files, about: task)
        }
        session.resumeReports = { [weak self] in self?.deliverReports(to: taskID) }
        session.onUserStop = { [weak self] in self?.interruptCascade(taskID) }
        session.onStartBlocked = { [weak self, weak session] in
            guard let self, let session, !session.isRunning, !session.worksInBackground,
                  let current = try? self.store?.task(taskID), current.status == .running else { return }
            self.interruptCascade(taskID)
            self.setStatus(.waiting, of: current)
        }
        session.onTurnFinished = { [weak self] turn in
            guard let self else { return }
            self.keep(turn, of: taskID)
            if self.shownTask != taskID { self.finishedUnseen.insert(taskID) }
        }
        // An agent at work is a task at work, whatever started its turn (the user, 2026-12-15: a task waited for
        // them while its agent worked).
        session.saveInterruptedDraft = { [weak self, weak session] in
            guard let self, let session, let turn = session.turns.last, !turn.unprompted else { return }
            let parts = [turn.question] + turn.added.map(\.text)
            let files = turn.files + turn.added.flatMap { session.addedFiles[$0.id] ?? [] }
            let draft = TaskStore.Draft(text: parts.filter { !$0.isEmpty }.joined(separator: "\n\n"), files: files)
            self.perform { try $0.stagePrompt(turn.question, for: taskID, draft: draft) }
        }
        session.onTurnStarted = { [weak self, weak session] in
            guard let self, let session, let task = self.task(taskID) else { return }
            session.addedFiles.removeAll()
            if let turn = session.turns.last {
                let item = TaskJournal(id: turn.id, taskID: taskID, agent: turn.agentID, started: turn.asked)
                session.journal = item
                session.saveJournal(item)
            }
            session.saveInterruptedDraft()
            guard task.status != .running else { return }
            // A turn the program took by itself — its background work came back — doesn't take up a task put aside:
            // it stops, as the task did (a review, 2026-12-17: a paused task came back to work on its own).
            if task.status.putsAside, session.turns.last?.unprompted == true {
                session.stop()
                return
            }
            self.setStatus(.running, of: task)
        }
        session.onApprovalChanged = { [weak self] waiting in
            guard let self, let task = self.task(taskID) else { return }
            self.approvalChanged(waiting, for: task)
        }
        session.onBackgroundChanged = { [weak self] working in
            guard !working else { return }
            self?.sessions[taskID]?.releaseCompletedTask()
            self?.backgroundEnded(of: taskID)
        }
        session.onCommandChanged = { [weak self] helper in self?.commandChanged(helper, in: taskID) }
        // The project's MCP servers start with the task's conversation, not only with the project's page: a task
        // opened in the Tasks window had none, and an agent there no Figma.
        mcp.connectIfNeeded()
        session.prepareTools = { [weak self] in await self?.mcp.ready() }
        session.projectToolRevision = { [weak self] in self?.mcp.revision }
        session.serverToolNames = { [weak self] in
            guard let hub = self?.hub else { return [] }
            return ServersModel().servers(projects: hub.projects()).map(\.name)
        }
        session.extraTools = { [weak self, weak session] agent in
            guard let self else { return [] }
            // The lead runs a goal with its task tools as well; everyone gets the task's diff and the project's MCP servers.
            let diff = TaskDiffTool(changesSinceReview: { [weak self] in
                await self?.taskDiff(taskID, sinceReviewBy: agent.id)
            }) { [weak self] in await self?.taskDiff(taskID) }
            // A colleague consulted via ask_agent gets extraTools too. Consulting the lead
            // must not let another agent create or dispatch tasks through that conversation.
            let solo = UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goalID))
            let leadsSession = !solo && self.isLead(agent.id) && session?.agent.id == agent.id
            return (leadsSession ? self.leadTools(for: taskID) : []) + [diff] + self.codeGraphTools() + (solo ? [] : self.passTools(for: taskID, by: agent.id))
                + self.serverJobTools(for: taskID) + BrowserTools.tools(self.browser) + self.teamTools() + self.flagTools(for: taskID) + self.mcpTools(for: agent.id)
        }
        sessions[task.id] = session
        #if DEBUG
        // `-StudioDemoRun YES`: a task's chat opens on a run caught mid-work, to see how steps look.
        if let run = UserDefaults.standard.string(forKey: "StudioDemoRun"), run != "NO" { session.showDemoRun() }
        // `-StudioDemoPauseAfter <seconds>`: the task is put back in the queue that long into its run, as a pause
        // by the user or a lead is: its agent should stop there.
        let pauseAfter = UserDefaults.standard.integer(forKey: "StudioDemoPauseAfter")
        if pauseAfter > 0 {
            Task { [weak self, taskID = task.id] in
                try? await Task.sleep(for: .seconds(pauseAfter))
                guard let self, let task = self.task(taskID) else { return }
                self.setStatus(.queued, of: task)
            }
        }
        // `-StudioDemoComment <text>`: a comment comes from the tracker a few seconds into the conversation.
        if let text = UserDefaults.standard.string(forKey: "StudioDemoComment"), let store {
            Task { [taskID = task.id] in
                try? await Task.sleep(for: .seconds(4))
                try? store.append(TaskEntry(taskID: taskID, kind: .trackerComment(id: UUID().uuidString, author: "Anna Petrova", text: text)))
            }
        }
        #endif
        return session
    }

    /// Asks the task's current agent; a task with nobody on it, or asked of another agent, passes to that agent first.
    func ask(_ question: String, files: [URL] = [], about task: ProjectTask) {
        let session = session(for: task)
        guard let current = perform({ try $0.task(task.id) }) ?? nil else { return }
        if current.assignee != session.agent.id {
            guard perform({ try $0.handOff(task.id, to: session.agent.id, note: "") }) != nil else { return }
            session.startFresh()
        }
        setStatus(.running, of: task)
        session.ask(question, files: files)
    }

    /// Hands the task with its history to `agent` and sets it to work, with the note as its first instruction;
    func handOff(_ task: ProjectTask, to agent: AgentProfile, note: String, byAgent: Bool = false, automation: Bool = false) {
        if isLead(agent.id) { session(for: task).reportHistory = TaskRepetition() }
        let session = session(for: task)
        // The automation question already contains the complete instructions. Avoid a clipped copy in the briefing.
        guard perform({ try $0.handOff(task.id, to: agent.id, note: automation ? "" : note) }) != nil else { return }
        session.agent = agent
        // A task that comes back to an agent whose program worked on it before — @dev after @review — goes on in
        // that program's own session: started anew, it read the instructions and the repository again at full price
        // on every hop.
        let back = session.keptSession != nil
        session.startFresh(keepingAgentSession: true)
        setStatus(.running, of: task)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let asked = note.isEmpty ? String(localized: "Take over this task: look at what was done and carry on.") : note
        let followUp = agent.id == "review" && TaskDiffTool.reviewBaseline(entries[task.id] ?? [], reviewer: agent.id) != nil
        let hint = followUp ? "For this follow-up, start with task_diff(since_review: true). Check the full task patch if the scope changed or you need earlier context.\n\n" : ""
        session.ask(hint + (back ? "The task is back with you after other agents worked on it; what they did is in its history and its diff. Their note:\n\n" + asked : asked), byAgent: byAgent, automation: automation)
    }

    /// Follows the session: waiting while it asks the user, running again once answered.
    func approvalChanged(_ isWaiting: Bool, for task: ProjectTask) {
        // Stopping a session clears approval before the observed task list sees the committed pause.
        guard let current = try? store?.task(task.id) else { return }
        if isWaiting, current.status == .running {
            setStatus(.waiting, of: current)
            // A tool's request carries Allow and Deny in its notification; a plan is read in the task first.
            let request = sessions[task.id].flatMap { $0.approval }.flatMap { $0.call.arguments["plan"]?.stringValue == nil ? $0 : nil }
            if request != nil, let session = sessions[task.id] { ApprovalDesk.keep(session, for: current.id, title: current.title) }
            let body = request.map { "@" + $0.requester + " · " + String(localized: "Run \($0.spec.name)?") } ?? String(localized: "An agent asks to go on.")
            // Chosen in Settings → Agents at Work: the request in its floating window at once, without a notification.
            if request != nil, ApprovalStyle.chosen == .window, let session = sessions[task.id] {
                if !Notifier.isInView(current.id, shown: shownTask) { ApprovalPanel.show(session, task: current.id, title: current.title) }
            } else if case .automation = current.source {
                Notifier.post(title: current.title, body: body, needsYou: true, task: current.id, approval: request?.id)
            } else if Notifier.aboutAgents, !Notifier.isInView(current.id, shown: shownTask) {
                Notifier.post(title: current.title, body: body, needsYou: true,
                              subtitle: project.name + " · " + String(localized: "Needs you"), task: current.id, approval: request?.id)
            }
        }
        if !isWaiting, current.status == .waiting, sessions[task.id]?.isRunning == true { setStatus(.running, of: current) }
    }

    /// A command the agent left running in the background is a subtask while it runs, saying what it does, and is
    /// closed with how it ended: the user sees the task is at work and on what (the user, 2026-12-24).
    func commandChanged(_ helper: AgentHelper, in taskID: ProjectTask.ID) {
        guard let session = sessions[taskID] else { return }
        if helper.isRunning {
            guard session.commandTasks[helper.id] == nil else { return }
            let title = helper.title.isEmpty ? helper.prompt : helper.title
            let name = Self.backgroundTitlePrefix + String(title.prefix(80))
            let note = helper.keepsTaskAtWork
                ? String(localized: "A command the agent left running; the task stays at work until it ends.")
                : String(localized: "Runs until stopped, such as a server or a watcher; the task doesn't wait for it.")
            let details = [helper.prompt, note].filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard let subtask = create(title: name, details: details, source: .user, parent: taskID) else { return }
            session.commandTasks[helper.id] = subtask.id
            // A server stays in review: a running subtask would keep a lead's goal at work for it.
            setStatus(helper.keepsTaskAtWork ? .running : .review, of: subtask, inTracker: false)
        } else {
            guard let id = session.commandTasks.removeValue(forKey: helper.id), let subtask = task(id) else { return }
            let outcome = helper.stopped ? String(localized: "Stopped.") : helper.failed ? String(localized: "Failed.") : String(localized: "Finished.")
            let report = [subtask.details, outcome, helper.report].filter { !$0.isEmpty }.joined(separator: "\n\n")
            rename(subtask, to: subtask.title, details: report)
            if let fresh = task(id) { setStatus(.done, of: fresh, inTracker: false) }
        }
    }

    /// The start of a background command's subtask title, in the user's language.
    static var backgroundTitlePrefix: String { String(localized: "In the background: %@").replacingOccurrences(of: "%@", with: "") }

    /// Background commands' subtasks left open when AI Studio last quit: their commands went with it, and an open one
    /// would hold its goal back for ever. Closed at launch, saying so.
    func closeLeftBackgroundSubtasks() {
        let prefix = Self.backgroundTitlePrefix
        let left = (perform { try $0.tasks(in: project.id) } ?? []).filter {
            $0.parentID != nil && $0.assignee == nil && $0.status != .done && $0.title.hasPrefix(prefix)
        }
        for subtask in left {
            rename(subtask, to: subtask.title, details: [subtask.details, String(localized: "Stopped with AI Studio.")].joined(separator: "\n\n"))
            if let fresh = task(subtask.id) ?? perform({ try $0.tasks(in: project.id) })?.first(where: { $0.id == subtask.id }) {
                setStatus(.done, of: fresh, inTracker: false)
            }
        }
    }

    /// The last of a finished turn's subagents or workflows ended: the task is the user's — unless its program takes
    /// a turn of its own with what came back, as Claude Code does, which then ends it as any turn. A few seconds'
    /// grace for that turn to start, so the task doesn't flicker to waiting and back.
    func backgroundEnded(of taskID: ProjectTask.ID) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let session = self.sessions[taskID], !session.isRunning, !session.worksInBackground,
                  !session.willSendQueued, let task = self.task(taskID), task.status == .running else { return }
            // A goal stays at work while the tasks its lead gave out are.
            if self.isLead(task.assignee), (self.perform({ try $0.subtasks(of: taskID) }) ?? []).contains(where: { $0.status == .running }) { return }
            self.setStatus(.waiting, of: task)
        }
    }

    /// The project's VS Code setup for an agent's briefing, so it builds, runs and debugs as the project does instead of
    /// working out commands of its own (the user, 2026-12-15: agents got lost and started the wrong server).
    func vscodeBriefing() -> String? {
        let launches = debugger.compounds.map(\.name) + debugger.launchConfigurations.map(\.name)
        let tasks = runs.configurations.filter { $0.source == .vscode }.map(\.title)
        guard !launches.isEmpty || !tasks.isEmpty else { return nil }
        return ProjectMap.configurations(launches: launches, tasks: tasks)
    }

    /// Writes each repository's working copy as a git tree before an agent's turn, kept on the task to bring back.
    func checkpoint(_ taskID: ProjectTask.ID) async -> [String: String] {
        let host = ProjectHosts.host(for: project)
        var trees: [String: String] = [:]
        for folder in folders(for: taskID) {
            if let tree = await Checkpoints.snapshot(folder, on: host) { trees[folder] = tree }
        }
        guard !trees.isEmpty else { return [:] }
        // A turn that changed nothing leaves the same trees: the checkpoint before it already keeps them.
        let last = (entries[taskID] ?? perform({ try $0.entries(of: taskID) }) ?? []).last { if case .checkpoint = $0.kind { true } else { false } }
        if case .checkpoint(let kept)? = last?.kind, kept == trees { return trees }
        perform { try $0.append(TaskEntry(taskID: taskID, kind: .checkpoint(trees: trees))) }
        return trees
    }

    /// What the task has changed since its first checkpoint, per repository, as a patch; nil when it has none.
    func taskDiff(_ taskID: ProjectTask.ID, sinceReviewBy reviewer: String? = nil) async -> String? {
        let history = entries[taskID] ?? perform({ try $0.entries(of: taskID) }) ?? []
        let first = history.first { if case .checkpoint = $0.kind { true } else { false } }
        guard case .checkpoint(let original)? = first?.kind else { return nil }
        let trees: [String: String]
        if let reviewer {
            guard let baseline = TaskDiffTool.reviewBaseline(history, reviewer: reviewer),
                  Set(baseline.keys) == Set(original.keys), Set(baseline.keys) == Set(folders(for: taskID)) else { return nil }
            trees = baseline
        } else { trees = original }
        let host = ProjectHosts.host(for: project)
        var parts: [String] = []
        for (folder, tree) in trees.sorted(by: { $0.key < $1.key }) {
            guard let patch = await Checkpoints.diff(since: tree, in: folder, on: host) else {
                if reviewer != nil { return nil }
                parts.append("[Could not compare \(folder). Check this repository separately.]")
                continue
            }
            if patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            parts.append(trees.count > 1 ? "# " + (folder as NSString).lastPathComponent + "\n" + patch : patch)
        }
        return parts.joined(separator: "\n\n")
    }

    /// What bringing back a checkpoint would change, per repository: `git diff --name-status` lines.
    func filesChanged(since trees: [String: String]) async -> [String] {
        let host = ProjectHosts.host(for: project)
        var lines: [String] = []
        let many = trees.count > 1
        for (folder, tree) in trees.sorted(by: { $0.key < $1.key }) {
            let name = (folder as NSString).lastPathComponent
            for line in await Checkpoints.changes(since: tree, in: folder, on: host) ?? [] {
                lines.append(many ? name + ": " + line : line)
            }
        }
        return lines
    }

    /// Puts the project's files back as a checkpoint kept them.
    func restore(_ trees: [String: String]) async throws {
        let host = ProjectHosts.host(for: project)
        for (folder, tree) in trees { try await Checkpoints.restore(tree, in: folder, on: host) }
        changes.refresh()
    }

    func keep(_ turn: AgentSession.Turn, of taskID: ProjectTask.ID) {
        changes.refresh()
        // Nobody at work in the project: Xcode's bridge stops, and its hammer leaves the menu bar (the user, 2026-12-17).
        if !sessions.values.contains(where: \.isRunning) { mcp.releaseOnDemand() }
        // An automation's work tells the user when it is done or needs them; theirs they see themselves.
        let isRunTurn = automationTurns.remove(taskID) != nil
        // Flagged by its agent, or a tool it needed never worked: the answer is short of what was asked.
        let flagged = flaggedForUser.removeValue(forKey: taskID) ?? (isRunTurn && turn.errorMessage == nil ? AutomationTurn.trouble(in: turn.transcript.steps) : nil)
        // Its subagents or workflow still at work: not the user's yet, and nothing to tell them.
        let inBackground = turn.errorMessage == nil && sessions[taskID]?.worksInBackground == true
        let review = deploymentReviews.removeValue(forKey: taskID)
        let clean = !Task.isCancelled
            && turn.transcript.isFinished && turn.errorMessage == nil && flagged == nil && !turn.transcript.isRefused
            && turn.transcript.pausedAfter == nil && !turn.transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sessions[taskID]?.approval == nil && !turn.added.hasPending
            && !turn.transcript.steps.contains { [.running, .denied, .stopped].contains($0.state) }
            && AutomationTurn.trouble(in: turn.transcript.steps) == nil
        if let session = sessions[taskID], var item = session.journal, item.id == turn.id {
            item.outcome = clean ? .answered : .interrupted
            session.journal = item
            session.saveJournal(item)
        }
        if !inBackground, let task = self.task(taskID), case .automation = task.source {
            Notifier.post(title: task.title, body: turn.errorMessage ?? flagged ?? turn.transcript.text, needsYou: turn.errorMessage != nil || flagged != nil, task: taskID)
        } else if review == nil, !inBackground, let task = self.task(taskID), task.parentID == nil, Notifier.aboutAgents, !Notifier.isInView(taskID, shown: shownTask),
                  sessions[taskID]?.queued.isEmpty ?? true {
            // The user's own task: told once an agent is done with a turn and it is theirs again — not a lead's
            // subtask, whose lead reports, nor a turn with the user's next message queued after it.
            let agent = turn.agentID.isEmpty ? "" : "@" + turn.agentID + " · "
            Notifier.post(title: task.title, body: turn.errorMessage ?? turn.transcript.text, needsYou: true,
                          subtitle: project.name + " · " + agent + (turn.errorMessage == nil ? String(localized: "Waiting for you") : String(localized: "Failed")), task: taskID)
        }
        let steps = turn.transcript.steps.map { $0.subject.isEmpty ? $0.tool : "\($0.tool) \($0.subject)" }
        var cost = TurnCost(engine: turn.engine ?? "", inputTokens: turn.usage.input, outputTokens: turn.usage.output, cachedTokens: turn.usage.cached)
        if turn.inputEstimate.total > 0 { cost.inputEstimate = try? JSONEncoder().encode(turn.inputEstimate) }
        let entry = TaskEntry(id: turn.id, taskID: taskID, kind: .turn(agentID: turn.agentID, prompt: turn.added.kept(with: turn.question),
                                                        answer: turn.transcript.text, steps: steps, error: turn.errorMessage, cost: cost))
        let saved = perform { try $0.append(entry) } != nil
        if saved, clean, !inBackground, !turn.unprompted,
           UserDefaults.standard.object(forKey: "LearnChecks." + project.id.uuidString) as? Bool ?? true,
           let item = sessions[taskID]?.journal, item.id == turn.id, let memory = MemoryBook.store {
            do {
                if try memory.learnChecks(from: item, projectID: project.id) {
                    for session in sessions.values { session.loadedMemory = nil }
                }
            } catch { errorMessage = error.localizedDescription }
        }
        if saved, clean, !inBackground, !turn.unprompted,
           UserDefaults.standard.object(forKey: "LearnWorkflows." + project.id.uuidString) as? Bool ?? true {
            var settings = project.roleSkills[turn.agentID] ?? RoleSkills()
            let previous = settings
            settings.learn(from: turn.transcript.steps.map { (tool: $0.tool, succeeded: $0.state == .done) })
            if settings != previous {
                changeProject { $0.roleSkills[turn.agentID] = settings }
                for session in sessions.values { session.loadedSkills = nil }
            }
        }
        guard let task = perform({ try $0.task(taskID) }) ?? nil else { return }
        // The user's next message, queued while the agent worked, starts the next turn at once: still at work. So is
        // a turn whose subagents or workflow work on after it (the user, 2026-12-17: a task waited for them while its
        // Workflow worked) — it is the user's once they end, in `backgroundEnded(of:)`.
        let goesOn = sessions[taskID]?.queued.isEmpty == false || inBackground
        if completeCascade(taskID, turn: turn, clean: clean && saved && !goesOn && sessions[taskID]?.queuePaused != true) {
            return
        }
        if var cycle = deliveryCycles[taskID], cycle.agent != nil {
            cycle.complete(agent: turn.agentID, prompt: turn.question, answer: turn.transcript.text,
                           clean: clean && saved && !goesOn && task.status == .running && !turn.added.hasPending)
            if let link = cycle.link, mcp.servers.filter(link.matches).count != 1 {
                deliveryCycles[taskID] = nil
                errorMessage = String(localized: "Configure one built-in Git server with a matching host to review here.")
            } else {
                deliveryCycles[taskID] = cycle
                if cycle.agent != nil {
                    Task { @MainActor in
                        await Task.yield()
                        self.runDeliveryStage(task, cycle: cycle)
                    }
                    return
                }
            }
        }
        if !goesOn, clean, saved, let review, review.turn == turn.id, isLead(turn.agentID),
           sessions[taskID]?.reports.isEmpty != false,
           (perform { try $0.finishAfterDeployment(taskID, deployment: review.child, lead: turn.agentID,
                                                   verification: review.verification) }) == true {
            statusChanges[taskID, default: 0] += 1
            Task { await releaseOwnCopy(taskID) }
            return
        }
        let submitted: Bool
        if !goesOn, clean, saved, let lead = task.createdByLead, isLead(lead) {
            submitted = perform { try $0.submitForReview(taskID, lead: lead) } == true
        } else {
            submitted = false
        }
        if inBackground, task.status == .waiting {
            setStatus(.running, of: task)
        } else if !submitted, task.status == .running || task.status == .waiting, !inBackground, sessions[taskID]?.willSendQueued != true {
            setStatus(.waiting, of: task)
        }
        guard !Task.isCancelled, sessions[taskID]?.queuePaused != true else { return }
        if isLead(turn.agentID) {
            // Only direct assignments report back to this lead. Deeper work has its own coordinator.
            guard !task.status.putsAside else { return }
            if turn.errorMessage == nil, task.status != .done, (perform({ try $0.subtasks(of: taskID) }) ?? []).contains(where: { $0.status == .running }) {
                setStatus(.running, of: task)
            }
            deliverReports(to: taskID)
        } else if !goesOn, !task.status.putsAside, let parentID = task.parentID, let goal = perform({ try $0.task(parentID) }) ?? nil, goal.status != .done, isLead(goal.assignee) {
            // Not of a task put aside: its agent was stopped, and the lead would give it out again.
            let text = task.report(agent: turn.agentID, answer: turn.transcript.text, error: turn.errorMessage)
            report(TaskReport(child: taskID, agent: turn.agentID, text: text, submittedForReview: submitted), to: goal)
        }
    }

    /// Tells the user of comments on tasks they aren't looking at and of new tasks a tracker brought: one
    /// notification per task, or one for many.
    private func notifyTrackerNews(_ result: SourceSyncResult, from source: TaskSourceConfig) {
        guard Notifier.aboutTracker else { return }
        let commented = result.commented.filter { !Notifier.isInView($0.key, shown: shownTask) }
        let tracker = project.name + " · " + source.title
        if commented.count + result.created.count > 4 {
            Notifier.post(title: tracker, body: String(localized: "\(result.created.count) new tasks, comments on \(commented.count)."), needsYou: false,
                          subtitle: String(localized: "Tracker news"))
            return
        }
        for (id, count) in commented {
            guard let task = self.task(id) else { continue }
            Notifier.post(title: task.title, body: String(localized: "\(count) new comments in the tracker."), needsYou: false,
                          subtitle: tracker, task: id)
        }
        for task in result.created {
            Notifier.post(title: task.title, body: String(localized: "A new task from the tracker, in the queue."), needsYou: false,
                          subtitle: tracker, task: task.id)
        }
    }

    // MARK: Where the project runs

    /// A command-line agent's place: in a sandbox project its own sandbox of its kit over the same
    /// repositories, made the first time; elsewhere the project's host, where it only reads.
    func cliPlace(_ agent: CLIAgent, task taskID: ProjectTask.ID, note: @escaping @MainActor (String) -> Void) async throws -> (host: any ProjectHost, folder: String, freely: Bool) {
        guard let folder = folders(for: taskID).first else { throw HostFailure(String(localized: "The project has no repository.")) }
        guard project.environment.kind == .sandbox else { return (ProjectHosts.host(for: project), folder, false) }
        let sandbox = ProjectSandbox(project: project, agentKit: agent.kit)
        try await DockerSandboxes.ensureDaemon()
        if try await sandbox.state() == .notCreated {
            note(String(localized: "Creating \(agent.name)’s sandbox…"))
            try await sandbox.create { _ in }
        }
        return (SandboxHost(name: sandbox.name), sandbox.hostFolders[0].path(percentEncoded: false), true)
    }

    /// The built-in tools that don't touch the project's files, and the file and shell tools of its host.
    func hostTools(for task: ProjectTask? = nil) -> [any AgentKit.Tool] {
        let place: HostTools.Place = switch project.environment {
        case .local: .local
        case .ssh: .ssh
        case .sandbox: .sandbox
        }
        // A task in its own worktrees works there; the project's runs stay with the main working copy.
        let folders = task.map { self.folders(for: $0.id) } ?? ProjectHosts.folders(of: project)
        let host = HostTools(host: ProjectHosts.host(for: project), place: place, folders: folders)
        let runTools = RunTools(controller: AgentRunController(runs: runs), isSandbox: place == .sandbox)
        let platforms = platforms()
        // Apple's apps, Swift packages for the Mac and devices are debugged on this Mac for a project elsewhere.
        let debugTools = DebugTools(
            controller: AgentDebugController(debugger: debugger, runs: runs),
            root: folders.first ?? "/", isSandbox: place == .sandbox,
            offersMac: project.environment.kind != .local && (platforms.apple || platforms.android)
        )
        // Simulators are on this Mac whatever the project's place, for apps built here or through Xcode.
        // Builds go into the task's own DerivedData; a project elsewhere is built from a copy on this Mac.
        // Each tool's description goes with every request: Apple's and Android's only to a project that builds for them.
        let key = task.map { XcodeTools.TaskKey(id: "\($0.id)", title: $0.title) }
        let xcode = XcodeTools(task: key, root: project.environment.kind == .local ? folders.first : nil, copy: macCopy(of: folders.first, for: key))
        let simulators = platforms.apple && SimulatorTools.isAvailable
            ? SimulatorTools(axe: ToolUpdates.axe.installed?.executable).all + DeviceTools().all + xcode.all : []
        // An APK built where the project is comes here to be installed.
        // Gradle builds on this Mac where Xcode does: the project's folder, or the copy of a project elsewhere.
        var androidTools = platforms.android ? AndroidTools.available()?.building(in: xcode) : nil
        if project.environment.kind != .local, let tools = androidTools {
            let host = ProjectHosts.host(for: project), root = folders.first ?? "/"
            androidTools = tools.fetching { path in
                let full = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
                let local = FileManager.default.temporaryDirectory.appending(path: "ai-studio-\(UUID().uuidString.prefix(8))-" + (full as NSString).lastPathComponent)
                try await host.download(full, to: local)
                return local
            }
        }
        let android = androidTools?.all ?? []
        // A task is the project's work: the Mac's calendar, reminders and clipboard stay with the chats.
        let builtin = BuiltinTools.all().filter { !HostTools.names.contains($0.spec.name) && !Self.personalTools.contains($0.spec.name) }
        // The Mac's apps' windows, to look at an app as it runs and go through its screens, wherever the project is.
        var tools: [any AgentKit.Tool] = builtin + host.all + runTools.all + debugTools.all + simulators + android + MacAppTools.all
        if let store, let task { tools.append(TaskHistoryTool(store: store, task: task)) }
        return tools
    }

    /// For a project in a sandbox, a container or on an SSH host, the Mac copy Xcode builds: the task's working copy
    /// there brought into a worktree of a repository on this Mac before each build (`MacBuildCopy`).
    func macCopy(of folder: String?, for task: XcodeTools.TaskKey?) -> XcodeTools.MacCopy? {
        guard project.environment.kind != .local, let folder else { return nil }
        let project = project
        // The task's own worktree there is a copy of the project's repository: its copy here is in that one's.
        let repository = ProjectHosts.folders(of: project).first { folder == $0 || folder.hasPrefix($0 + "/") } ?? folder
        let name = task?.id ?? "project"
        return XcodeTools.MacCopy(of: folder) {
            try await MacBuildCopy.copy(of: folder, repository: repository, for: project, task: name) ?? folder
        }
    }

    static let personalTools: Set<String> = [
        "calendar_events", "create_event", "reminders", "create_reminder", "complete_reminder", "read_clipboard", "write_clipboard",
    ]

    /// Whether the project builds for Apple's platforms or Android, from what its repositories hold at the top:
    /// an Xcode project, a Swift package or Flutter; Gradle or an android folder. A project elsewhere than this Mac
    /// is looked into once over its host (`learnPlatforms`); until then it gets both. Each answer is ~45 tool
    /// descriptions on every request of every agent, so a Go service over SSH shouldn't carry the simulators.
    func platforms() -> (apple: Bool, android: Bool) {
        if let known = platformsFound { return known }
        guard project.environment.kind == .local else { return (true, true) }
        var names: [String] = []
        for folder in ProjectHosts.folders(of: project) {
            names += (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        }
        let found = Self.platforms(in: names)
        platformsFound = found
        return found
    }

    /// Reads the top of a project's repositories on its host, once, for `platforms()`.
    func learnPlatforms() async {
        guard platformsFound == nil, project.environment.kind != .local else { return }
        let host = ProjectHosts.host(for: project)
        var names: [String] = []
        for folder in ProjectHosts.folders(of: project) {
            guard let listed = try? await host.run("ls -1A", in: folder, timeout: .seconds(30)), listed.status == 0 else { return }
            names += listed.output.split(separator: "\n").map(String.init)
        }
        platformsFound = Self.platforms(in: names)
    }

    static func platforms(in names: [String]) -> (apple: Bool, android: Bool) {
        var apple = false
        var android = false
        for name in names {
            if name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") || ["Package.swift", "Podfile", "project.yml", "ios", "macos"].contains(name) {
                apple = true
            }
            if name.hasPrefix("build.gradle") || name.hasPrefix("settings.gradle") || name == "android" { android = true }
            if name == "pubspec.yaml" { apple = true; android = true }
        }
        return (apple, android)
    }

    /// Where the project is, for the agent's instructions.
    func workplaceText(for taskID: ProjectTask.ID? = nil) -> String? {
        let folders = taskID.map(folders(for:)) ?? ProjectHosts.folders(of: project)
        guard !folders.isEmpty else { return nil }
        let place = switch project.environment {
        case .local: "on this Mac"
        case .ssh(let host, _): "on the SSH host \(host); your file and shell tools work there"
        case .sandbox: "in a Docker Sandbox; your file and shell tools work inside it, and only its copy changes"
        }
        // A task's own worktrees are named by the task; the repositories keep their own names in the list.
        let own = taskID.flatMap(ownCopy(of:))
        let note = own.map { " This task has its own git worktree on the branch \($0.branch), apart from the project's main working copy and its other tasks: work only there, and leave the main copy alone." } ?? ""
        if folders.count == 1 {
            return "The project is \(place), in \(folders[0]). Work there unless asked otherwise." + note
        }
        let names = ProjectHosts.folders(of: project).map { ($0 as NSString).lastPathComponent }
        let list = zip(names, folders).map { "- \($0): \($1)" }.joined(separator: "\n")
        return "The project is \(place) and spans these repositories; the first is the main one, where relative paths start:\n\(list)" + note
    }

    /// The project's MCP servers' tools that `agent` gets: those of the servers set for it, or for every agent.
    func mcpTools(for agent: String) -> [any AgentKit.Tool] {
        let servers = Dictionary(project.mcpServers.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return mcp.tools.filter { tool in
            guard let tool = tool as? MCPTool, let server = servers[tool.server] else { return true }
            return server.serves(agent)
        }
    }

    // MARK: @lead

    func setSolo(_ enabled: Bool, goal: UUID, keeping active: UUID) {
        UserDefaults.standard.set(enabled, forKey: TaskExecution.soloKey(goal))
        let ids = [goal] + subtaskTree(of: goal).map(\.id)
        for id in ids {
            let session = sessions[id]
            session?.bridgeListChanged()
            guard enabled else { continue }
            stopCascade(id)
            session?.reports = []
            deploymentReviews[id] = nil
            deliveryCycles[id] = nil
            session?.pendingHandOff = nil
            guard id != active, let session else { continue }
            session.holdAutomaticTurns()
            if session.canStop { session.stopByUser() }
            if let current = try? store?.task(id), current.status == .running {
                setStatus(.waiting, of: current, inTracker: false)
            }
        }
    }

    /// `@lead`'s task tools for a goal; giving work starts that agent's session on the task.
    func leadTools(for goalID: ProjectTask.ID) -> [any Tool] {
        guard cascade(for: goalID)?.active != true, let store, let goal = perform({ try $0.task(goalID) }) ?? nil else { return [] }
        let reviewed: @Sendable (UUID, String) async -> Void = { [weak self] child, verification in
            await MainActor.run {
                guard let self, let session = self.sessions[goalID], session.isRunning,
                      let turn = session.turns.last else { return }
                self.deploymentReviews[goalID] = (turn.id, child, verification)
            }
        }
        // Through the workspace: a task put aside stops its agent, one closed the tasks under it.
        let setStatus: @Sendable (ProjectTask.ID, TaskStatus) async throws -> Void = { [weak self] id, status in
            try await MainActor.run {
                guard let self, let task = try self.store?.task(id) else { throw HostFailure("The task is gone.") }
                try self.applyStatus(status, of: task, origin: .lead, inTracker: false)
            }
        }
        return LeadTools(goal: goal, agents: agents.map(\.id), lead: leadID ?? "lead", store: store, deploymentReviewed: reviewed, setStatus: setStatus,
                         refusal: { [weak self] in
            await MainActor.run {
                guard let session = self?.sessions[goalID] else { return "Task closed." }
                return session.delegationRefusal()
            }
        }) { [weak self] taskID, agent, note in
            await self?.dispatch(taskID, to: agent, note: note)
        }.all
    }

    func runDeliveryStage(_ task: ProjectTask, cycle: DeliveryCycle) {
        guard deliveryCycles[task.id] == cycle, let id = cycle.agent else { return }
        guard let current = perform({ try $0.task(task.id) }) ?? nil, current.parentID == nil,
              current.status != .done, (cycle.phase == .develop || !current.status.putsAside),
              !isWorking(task.id), sessions[task.id]?.worksInBackground != true,
              sessions[task.id]?.queued.isEmpty != false, sessions[task.id]?.reports.isEmpty != false,
              let worker = agents.first(where: { $0.id == id }) else {
            deliveryCycles[task.id] = nil
            errorMessage = String(localized: "Automatic handoff stopped. Check the task and available agents.")
            return
        }
        handOff(current, to: worker, note: cycle.instructions, byAgent: true)
    }

    func deliveryMerged(_ link: TaskReviewLink, task: ProjectTask) {
        guard var cycle = deliveryCycles[task.id], cycle.phase == .confirmation, cycle.link == link else { return }
        cycle.merged(link)
        deliveryCycles[task.id] = cycle
        runDeliveryStage(task, cycle: cycle)
    }

    func dispatch(_ taskID: ProjectTask.ID, to agentID: String, note: String) -> String? {
        guard let task = perform({ try $0.task(taskID) }) ?? nil else { return String(localized: "The task is gone.") }
        guard let agent = agents.first(where: { $0.id == agentID }) else { return "No agent @\(agentID) on this project." }
        if sessions[taskID]?.isRunning == true { return "@\(task.assignee ?? agentID) is still working on this task; wait for its report." }
        if let reason = session(for: task).delegationRefusal() { return reason }
        if task.status == .done { return "Already completed. Do not restart a closed task." }
        let worker = session(for: task)
        let key = TaskRepetition.transfer(to: agentID, note: note)
        guard !worker.transfers.repeats(key) else { return "Repeated assignment. Provide new instructions or report the blocker." }
        worker.transfers.record(key)
        if task.assignee == nil, let lead = task.createdByLead, isLead(lead),
           let name = UserDefaults.standard.string(forKey: assignmentTemplateKey), !name.isEmpty,
           let template = perform({ try $0.cascadeTemplates(project: project.id) })?.first(where: { $0.name == name }),
           template.acceptsAssignment(to: agentID, lead: lead) {
            if startCascade(template, on: task.id, assignment: note) { return nil }
            return errorMessage ?? String(localized: "Automatic handoff stopped. Check the task and available agents.")
        }
        handOff(task, to: agent, note: note, byAgent: true)
        return nil
    }

    /// Sends `@lead` a report on one of its goal's tasks — now if it is free, after its turn if not.
    func report(_ report: TaskReport, to goal: ProjectTask) {
        guard !UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goal.id)) else { return }
        let worker = session(for: goal)
        var queue = worker.reports
        let added = report.enqueue(in: &queue)
        worker.reports = queue
        let key = report.child.uuidString + report.agent + "\n" + report.text
        if added && worker.reportHistory.repeats(key) {
            worker.holdAutomaticTurns()
            perform { try $0.append(TaskEntry(taskID: goal.id, kind: .handOff(from: leadID ?? "lead", to: "you",
                note: String(localized: "Repeated subtask reports. Review the results before resuming the queue.")))) }
            if !worker.isRunning { setStatus(.waiting, of: goal) }
            return
        }
        if added { worker.reportHistory.record(key) }
        deliverReports(to: goal.id)
    }

    func deliverReports(to goalID: ProjectTask.ID) {
        guard var queue = sessions[goalID]?.reports, !queue.isEmpty, let goal = perform({ try $0.task(goalID) }) ?? nil else { return }
        // A late report must not restart a goal the user paused or closed.
        guard goal.status != .done, !goal.status.putsAside else {
            sessions[goalID]?.reports = []
            return
        }
        let session = session(for: goal)
        guard session.runState.acceptsReport(queuePaused: session.queuePaused),
              !session.isRunning, !session.isMakingOwnCopy, !session.willSendQueued else { return }
        guard session.delegationRefusal() == nil else {
            sessions[goalID]?.reports = []
            if goal.status == .running { setStatus(.waiting, of: goal, inTracker: false) }
            return
        }
        guard let children = try? store?.subtasks(of: goalID) else { return }
        let current = Dictionary(uniqueKeysWithValues: children.map { ($0.id, $0) })
        queue.removeAll { report in current[report.child].map(report.isCurrent) != true }
        var messages = queue.map(\.text)
        guard let next = ContextBudget.takeReports(from: &messages) else {
            sessions[goalID]?.reports = []
            return
        }
        queue.removeFirst(queue.count - messages.count)
        session.reports = queue
        if let lead = agents.first(where: { isLead($0.id) }) { session.agent = lead }
        ask(next, about: goal)
    }

    // MARK: Task sources

    /// How often the loop looks which sources are due: no source is read more often than this.
    static let syncInterval: Duration = .seconds(TaskSourceConfig.minimumRefresh)
    /// Reads the project's enabled task sources that are due — each no more often than its refresh interval, at
    /// least 30 seconds, unless `now` (Check Now) — and brings its tasks in step. The first time a source is read
    /// its items only queue up; after that, new ones go to the source's agent, if it has one.
    func syncSources(now: Bool = false) {
        guard let store else { return }
        // Asked again while reading, as when a source is added: read again once this round is over, or the new
        // source would wait for the next round.
        guard !isSyncing else { syncsAgain = true; return }
        #if DEBUG
        // The demo's sources are for looking at; they aren't read.
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        // A source taken out of the project takes the tasks it brought in that nobody worked on.
        _ = perform { try $0.removeLeftovers(in: project.id, keeping: Set(project.taskSources.map(\.id))) }
        let moment = Date.now
        let sources = TaskSourceSync.due(project.taskSources, lastRead: sourceReads, now: moment, force: now)
        guard !sources.isEmpty else { return }
        for source in sources { sourceReads[source.id] = moment }
        isSyncing = true
        let projectID = project.id
        Task {
            var handedOut = 0
            for source in sources {
                do {
                    let isFirst = try store.tasks(from: source.id, in: projectID).isEmpty
                    let result = try await TaskSourceSync.withRetries {
                        try await TaskSourceSync.run(source, project: projectID, tasks: store, vault: vault, mcpServers: self.project.mcpServers,
                                                     restoreDismissed: now, attachmentsFolder: { TaskAttachments.folder(of: $0) })
                    }
                    sourceErrors[source.id] = nil
                    // A task closed in its tracker closed the ones under it here.
                    closedWithGoal(result.closedSubtasks)
                    // Tasks cancelled there are gone from the database; their worktrees are removed here, as for a deleted task.
                    if !result.cancelledTasks.isEmpty {
                        let host = ProjectHosts.host(for: project)
                        let homes = MacBuildCopy.homes(for: project)
                        for gone in result.cancelledTasks {
                            // Its agent stops and its in-memory state goes, as for a task deleted by hand.
                            let id = gone.id
                            statusChanges[id] = nil
                            automationTurns.remove(id)
                            finishedUnseen.remove(id)
                            deliveryCycles[id] = nil
                            if trackerNews[id] != nil { trackerNews[id] = nil }
                            sessions[id]?.discardConversation()
                            sessions[id] = nil
                            entries[id] = nil
                            TaskAttachments.removeAll(of: gone.id)
                            if let branch = gone.branch {
                                for (folder, worktree) in gone.folders {
                                    await TaskWorktrees.remove(worktree, of: folder, branch: branch, on: host)
                                }
                            }
                            for home in homes { await MacBuildCopy.remove(task: "\(gone.id)", from: home) }
                        }
                    }
                    // New comments mark their tasks, unless open now; a source read the first time brings its
                    // items' old comments, which are nothing new.
                    if !isFirst {
                        for (id, count) in result.commented where id != shownTask { trackerNews[id, default: 0] += count }
                        notifyTrackerNews(result, from: source)
                    }
                    guard !isFirst, let handle = source.handTo, let agent = agents.first(where: { $0.id == handle }) else { continue }
                    for task in result.created where handedOut < TaskSourceSync.handOffLimit {
                        handOff(task, to: agent, note: String(localized: "A new issue came in as this task. Work on it."))
                        handedOut += 1
                    }
                } catch {
                    sourceErrors[source.id] = error.localizedDescription
                }
            }
            lastSync = .now
            isSyncing = false
            if syncsAgain {
                syncsAgain = false
                // Only what is due by then, and a source just added, which never was read.
                syncSources()
            }
        }
    }

    /// An issue from the Team page taken into the project's work: a task of the Jira source it was read through,
    /// kept in step with the issue from then on as the source's own are. One already taken is the same task.
    func takeIntoWork(_ item: SourceItem, from source: TaskSourceConfig) -> ProjectTask? {
        perform { store in
            if let known = try store.tasks(from: source.id, in: project.id)[item.reference] { return known }
            return try store.sync([item], from: source, in: project.id).created.first
        } ?? nil
    }

    @discardableResult
    func perform<T>(_ action: (TaskStore) throws -> T) -> T? {
        guard let store else {
            errorMessage = String(localized: "AI Studio’s database isn’t open, so tasks can’t be kept.")
            return nil
        }
        do {
            let result = try action(store)
            errorMessage = nil
            return result
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

#if DEBUG
extension TaskWorkspace {
    /// Demo-only permission exercise. The queued calls never execute tools.
    func exerciseTaskModes(_ goal: ProjectTask) async {
        guard let child = create(title: "Permission check", details: "", parent: goal.id) else { return }
        for _ in 0..<50 where task(child.id) == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard task(child.id) != nil else { return }
        let lead = session(for: goal)
        let worker = session(for: child)
        let call = ToolCall(id: UUID().uuidString, name: "shell", arguments: .object(["command": .string("swift test")]))
        let spec = ToolSpec(name: "shell", description: "Test", risk: .external, alwaysAsks: true)
        func pending(explicit: Bool) async -> PermissionDecision {
            await withCheckedContinuation { reply in
                worker.queue(.init(call: call, spec: spec, reply: reply, requester: "dev", requiresExplicitChoice: explicit))
            }
        }
        let first = Task { await pending(explicit: false) }
        while worker.approval == nil { await Task.yield() }
        lead.mode = .auto
        guard worker.inheritedAuto, worker.mode == .auto, worker.approval == nil,
              await first.value == .allow else { return }
        if let agent = agents.first(where: { $0.id != worker.agent.id }) { worker.agent = agent }
        guard worker.mode == .auto,
              let nested = create(title: "Nested", details: "", parent: child.id) else { return }
        let next = session(for: nested)
        guard next.mode == .auto else { return }
        for _ in 0..<50 where task(nested.id) == nil { try? await Task.sleep(for: .milliseconds(50)) }
        worker.mode = .manual
        guard !next.inheritedAuto else { return }
        worker.resumeInheritedAuto()
        guard next.inheritedAuto else { return }
        lead.mode = .manual
        guard !worker.inheritedAuto, !next.inheritedAuto else { return }
        let required = Task { await pending(explicit: true) }
        while worker.approval == nil { await Task.yield() }
        lead.mode = .auto
        guard worker.approval?.requiresExplicitChoice == true,
              let request = pendingRequests(under: goal.id).first,
              request.task.id == child.id, request.approval.requester == "dev",
              request.approval.summary == "swift test", pendingRequests(under: nested.id).isEmpty else { return }
        worker.resolve(.deny)
        guard await required.value == .deny, pendingRequests(under: goal.id).isEmpty else { return }
        soakReport("task modes passed")
    }
}
#endif

struct TaskRequest: Identifiable {
    let project: Project
    let task: ProjectTask
    let approval: AgentSession.Approval
    let count: Int
    var id: UUID { approval.id }
}

extension TaskWorkspace {
    /// Read live sessions, including nested work that is collapsed in the sidebar.
    func pendingRequests(under root: UUID? = nil) -> [TaskRequest] {
        sessions.compactMap { id, session -> TaskRequest? in
            guard let approval = session.approval, let task = task(id) else { return nil }
            if let root {
                guard id != root else { return nil }
                var parent = task.parentID
                var seen: Set<UUID> = [id]
                while let next = parent, next != root, seen.insert(next).inserted {
                    parent = self.task(next)?.parentID
                }
                guard parent == root else { return nil }
            }
            return TaskRequest(project: project, task: task, approval: approval, count: session.waitingApprovals.count + 1)
        }.sorted { $0.task.createdAt < $1.task.createdAt }
    }
}
