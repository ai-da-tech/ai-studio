import AgentClients
import AgentKit
import BuiltinTools
import Debugging
import Environments
import Foundation
import Observation
import Orchestration
import Secrets
import Running
import Store
import TaskSources

/// A project's tasks while its page is open: the list and each opened task's history, kept in step with the
/// database, and one agent session per task. Giving a task to an agent, handing it on and its status go
/// through here.
@MainActor
@Observable
final class TaskWorkspace {
    /// Kept current when the project is edited.
    var project: Project {
        didSet {
            mcp.update(servers: project.mcpServers, workingDirectory: project.localFolders.first)
            runs.terminalTarget(project, vault: vault)
            if project.taskSources != oldValue.taskSources { syncSources() }
        }
    }
    /// The project's MCP servers and their tools.
    let mcp: ProjectMCP
    /// What the project can run, and its runs.
    let runs: ProjectRuns
    /// The Databases page: the project's databases, through its MCP servers.
    let databases = ProjectDatabases()
    /// The Kubernetes page: the clusters of the project's Kubernetes MCP servers.
    let kubernetes = ProjectKubernetes()
    /// Its launch.json configurations, breakpoints and debug sessions.
    let debugger: ProjectDebugger
    /// Where the project's Flutter apps run and debug.
    let flutter: FlutterTargets
    /// Completions, definitions and problems from the project's language servers.
    let languages = ProjectLanguages()
    /// What has changed in its repositories, read again after each agent's turn.
    let changes = ProjectChanges()
    /// Its repositories' branches and the merge or rebase waiting, for the Git tab.
    let git = ProjectGit()
    private(set) var tasks: [ProjectTask] = []
    /// The tracker the board and the sidebar show tasks of — "GitLab", "Jira", "" for AI Studio's own — or nil
    /// for all of them.
    var trackerFilter: String?
    private(set) var entries: [ProjectTask.ID: [TaskEntry]] = [:]
    private(set) var errorMessage: String?
    /// Whether the task sources are being read now, and what went wrong the last time, by source.
    private(set) var isSyncing = false
    /// Asked to read the sources while reading them: once more when this round is over.
    @ObservationIgnored private var syncsAgain = false
    private(set) var sourceErrors: [TaskSourceConfig.ID: String] = [:]
    /// Counts each task's status changes in AI Studio, so only the last of a quick run of them reaches its tracker.
    @ObservationIgnored private var statusChanges: [ProjectTask.ID: Int] = [:]
    private(set) var lastSync: Date?
    private let store: TaskStore?
    let vault: any SecretVault
    private var syncLoop: Task<Void, Never>?
    /// The sandbox's blocked requests waiting for the user, when the project runs in one.
    let network = SandboxNetworkWatch()
    private var sessions: [ProjectTask.ID: AgentSession] = [:]
    private var watched: Set<ProjectTask.ID> = []
    /// Reports for `@lead` that wait while it is busy, by goal.
    private var pendingReports: [ProjectTask.ID: [String]] = [:]
    /// How many reports each goal has sent `@lead`, to stop a loop that never ends.
    private var reportCounts: [ProjectTask.ID: Int] = [:]
    /// Reports per goal before `@lead` stops and asks the user to look.
    static let reportLimit = 20

    /// Bumped when spend is recorded, so what shows it reads it again.
    private(set) var spendVersion = 0
    private let usage: UsageStore?

    init(project: Project, store: TaskStore?, usage: UsageStore? = nil, vault: any SecretVault) {
        self.project = project
        self.store = store
        self.usage = usage
        self.mcp = ProjectMCP(servers: project.mcpServers, workingDirectory: project.localFolders.first, vault: vault)
        self.runs = ProjectRuns(projectID: project.id)
        self.debugger = ProjectDebugger(projectID: project.id)
        self.flutter = FlutterTargets(projectID: project.id)
        debugger.flutterDevice = { [flutter] in flutter.chosen }
        self.vault = vault
        runs.terminalTarget(project, vault: vault)
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.network.sandbox = self.project.networkSandbox
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.string(forKey: "StudioDemoSandbox") == nil { return }
                #endif
                await self.network.refresh()
                try? await Task.sleep(for: SandboxNetworkWatch.interval)
            }
        }
        guard let store else { return }
        // The demo's sample tasks show as running, with nobody behind them.
        if !UserDefaults.standard.bool(forKey: "StudioDemo") { _ = try? store.interruptRunning(in: project.id) }
        syncLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.syncSources()
                try? await Task.sleep(for: Self.syncInterval)
            }
        }
        Task { [weak self, projectID = project.id] in
            do {
                for try await tasks in store.changes(in: projectID) { self?.tasks = tasks }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// The project's agents: its team, coordinator first; or the built-in ones it picked, in the order AI Studio
    /// lists them; `@default` when it has none.
    var agents: [AgentProfile] {
        if !project.team.isEmpty { return ProjectTeam.profiles(project.team) }
        let ids = Set(project.agentIDs.map(ExternalAgents.current))
        let chosen = (AgentProfile.builtIn + ExternalAgents.shared.profiles).filter { ids.contains($0.id) }
        return chosen.isEmpty ? [.general] : chosen
    }

    func task(_ id: ProjectTask.ID) -> ProjectTask? {
        tasks.first { $0.id == id }
    }

    @discardableResult
    /// A new task, or with `parent` a subtask of that one; any task can have subtasks, at any depth.
    func create(title: String, details: String, source: TaskSource = .user, parent: ProjectTask.ID? = nil) -> ProjectTask? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return perform { try $0.add(ProjectTask(projectID: project.id, title: title, details: details.trimmingCharacters(in: .whitespacesAndNewlines), source: source, parentID: parent)) }
    }

    /// A task's subtasks, oldest first.
    func subtasks(of id: ProjectTask.ID) -> [ProjectTask] {
        tasks.filter { $0.parentID == id }.sorted { $0.createdAt < $1.createdAt }
    }

    /// How a team member runs: its own provider and model (Settings' when it names none), its tools, its price;
    /// only the coordinator consults the others. Built-in agents run as Settings say.
    func policy(for agent: AgentProfile) -> AgentPolicy {
        guard let member = project.team.first(where: { $0.handle == agent.id }) else { return .standard(agent) }
        var rules = AgentPolicy.standard(agent)
        if let provider = ProviderKind(rawValue: member.provider) {
            rules.provider = provider
            rules.model = member.model.isEmpty ? ProviderSettings.model(for: provider) : member.model
        } else if !member.model.isEmpty {
            rules.model = member.model
        }
        rules.tools = member.tools
        rules.summary = member.whenToCall
        rules.canConsult = member.isCoordinator
        rules.isPaid = member.tier == .paid
        rules.dailyLimit = member.dailyLimit
        if let effort = member.effort, !effort.isEmpty { rules.effort = effort }
        return rules
    }

    /// What a task cost, by agent and model.
    func spend(of taskID: ProjectTask.ID) -> [AgentSpend] {
        _ = spendVersion
        return (try? usage?.spend(ofTask: taskID)) ?? []
    }

    /// A task's model turns one by one, the earliest first.
    func usage(of taskID: ProjectTask.ID) -> [UsageRecord] {
        _ = spendVersion
        return (try? usage?.records(ofTask: taskID)) ?? []
    }

    /// The project's spend this month, by agent and model.
    func monthSpend() -> [AgentSpend] {
        _ = spendVersion
        let start = Calendar.current.dateInterval(of: .month, for: .now)?.start ?? .now
        return (try? usage?.spend(ofProject: project.id, since: start)) ?? []
    }

    /// Money for a spend where the agent has prices in the team; nil shows tokens only.
    func cost(_ spend: AgentSpend) -> Double? {
        guard let member = project.team.first(where: { $0.handle == spend.agentID }), let input = member.priceInput, let output = member.priceOutput else { return nil }
        return spend.cost(input: input, output: output)
    }

    /// What the agents last answered on a task, for the feed.
    func latestAnswer(of id: ProjectTask.ID) -> String? {
        let entries = (perform { try $0.entries(of: id) }) ?? []
        for entry in entries.reversed() {
            if case .turn(_, _, let answer, _, let error) = entry.kind { return error.map { "⚠︎ " + $0 } ?? answer }
        }
        return nil
    }

    func rename(_ task: ProjectTask, to title: String, details: String) {
        var task = task
        task.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        task.details = details
        guard !task.title.isEmpty else { return }
        perform { try $0.update(task) }
    }

    /// Sets the status; with sync on for the task's source, the tracker's item moves along too, unless
    /// `inTracker` is false, as when a report has just moved it.
    func setStatus(_ status: TaskStatus, of task: ProjectTask, inTracker: Bool = true) {
        let changed = (self.task(task.id)?.status ?? task.status) != status
        perform { try $0.setStatus(status, of: task.id) }
        guard changed else { return }
        statusChanges[task.id, default: 0] += 1
        if inTracker { pushStatus(status, of: task) }
    }

    /// Moves the task's item in its tracker for the new status, in the background; what happened goes to the
    /// task's history, a failure to its source's row.
    private func pushStatus(_ status: TaskStatus, of task: ProjectTask) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        guard let origin = origin(of: task) else { return }
        let settings = TrackerSyncSettings.load(for: origin.source.id)
        guard settings.isOn, TrackerSyncSettings.statuses.contains(status) else { return }
        let vault = vault
        let id = task.id
        let change = statusChanges[id]
        Task {
            // An agent's turn goes running → review and back each time; only a status that holds is sent, so the
            // tracker's history and its watchers aren't flooded. A tracker already there takes no step.
            try? await Task.sleep(for: Self.trackerSettle)
            guard statusChanges[id] == change, self.task(id)?.status == status else { return }
            do {
                if let moved = try await TaskSourceReport.push(status, reference: origin.reference, source: origin.source, settings: settings, vault: vault, mcpServers: project.mcpServers) {
                    record(TaskEntry(taskID: task.id, kind: .movedInTracker(tracker: moved.tracker, state: moved.outcome.name)))
                }
                sourceErrors[origin.source.id] = nil
            } catch {
                sourceErrors[origin.source.id] = error.localizedDescription
            }
        }
    }

    /// How long a status must hold before the tracker hears of it.
    static let trackerSettle: Duration = .seconds(90)

    /// Creates an item for the task in the source's tracker and ties the task to it.
    func createInTracker(_ task: ProjectTask, source: TaskSourceConfig) async throws {
        guard let store else { return }
        try await TaskSourceSync.create(task, in: source, tasks: store, vault: vault, mcpServers: project.mcpServers)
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
        sessions[task.id]?.stop()
        sessions[task.id] = nil
        perform { try $0.remove(task.id) }
        TaskAttachments.removeAll(of: task.id)
    }

    /// Starts keeping the task's history in step with the database.
    func watchEntries(of id: ProjectTask.ID) {
        guard let store, watched.insert(id).inserted else { return }
        Task { [weak self] in
            do {
                for try await entries in store.entryChanges(of: id) { self?.entries[id] = entries }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// The task's conversation with its agents, made the first time it is asked for.
    func session(for task: ProjectTask) -> AgentSession {
        if let session = sessions[task.id] { return session }
        // A team's tasks start with its coordinator.
        let agent = agents.first { $0.id == task.assignee } ?? (project.team.isEmpty ? agents.first(where: { $0.id == "dev" }) : nil) ?? agents[0]
        let session = AgentSession(agent: agent)
        session.scope = .project(project.id)
        session.baseTools = { [weak self] in self?.hostTools(for: self?.task(task.id) ?? task) ?? BuiltinTools.all() }
        session.workplace = { [weak self] in self?.workplaceText() }
        session.consultants = { [weak self] in self?.agents ?? [] }
        session.policy = { [weak self] agent in self?.policy(for: agent) ?? .standard(agent) }
        session.onUsage = { [weak self] agentID, provider, model, tokens in
            guard let self else { return }
            try? self.usage?.record(UsageRecord(projectID: self.project.id, taskID: task.id, agentID: agentID, provider: provider.rawValue,
                                                model: model, inputTokens: tokens.input, outputTokens: tokens.output))
            self.spendVersion += 1
        }
        session.onHandOff = { [weak self] agent, note in
            guard let self, let current = self.task(task.id) else { return }
            self.handOff(current, to: agent, note: note, byAgent: true)
        }
        session.instructions = { [weak self] in
            guard let self else { return nil }
            let folders = ProjectHosts.folders(of: self.project)
            guard !folders.isEmpty else { return nil }
            return await ProjectInstructions.load(from: ProjectHosts.host(for: self.project), folders: folders)
        }
        session.hooks = { [weak self] in
            guard let self, let folder = ProjectHosts.folders(of: self.project).first else { return nil }
            return HookRunner(hooks: self.project.hooks, host: ProjectHosts.host(for: self.project), folder: folder)
        }
        session.skills = { [weak self] in
            guard let self else { return [] }
            let folders = ProjectHosts.folders(of: self.project)
            return await Skills.inProject(folders, on: ProjectHosts.host(for: self.project)) + Skills.onMac()
        }
        session.place = { [weak self] in
            guard let self, let folder = ProjectHosts.folders(of: self.project).first else { return nil }
            return (ProjectHosts.host(for: self.project), folder)
        }
        session.cliPlace = { [weak self] agent, note in
            guard let self else { throw HostFailure("Gone.") }
            return try await self.cliPlace(agent, note: note)
        }
        let taskID = task.id
        session.checkpoint = { [weak self] in await self?.checkpoint(taskID) }
        session.briefing = { [weak self] in
            guard let self, let task = self.task(taskID) else { return nil }
            let briefing = task.briefing(projectName: self.project.name, entries: self.entries[taskID] ?? [])
            guard let files = TaskAttachments.briefing(of: taskID, onThisMac: self.project.environment.kind == .local) else { return briefing }
            return briefing + "\n\n" + files
        }
        session.onTurnFinished = { [weak self] turn in self?.keep(turn, of: taskID) }
        session.onApprovalChanged = { [weak self] waiting in
            guard let self, let task = self.task(taskID) else { return }
            self.approvalChanged(waiting, for: task)
        }
        session.extraTools = { [weak self] agent in
            guard let self else { return [] }
            // @lead runs the goal with its task tools; the others get the project's MCP servers.
            return agent.id == "lead" ? self.leadTools(for: taskID) : self.mcp.tools
        }
        sessions[task.id] = session
        watchEntries(of: task.id)
        return session
    }

    /// Asks the task's current agent; a task with nobody on it, or asked of another agent, passes to that agent first.
    func ask(_ question: String, files: [URL] = [], about task: ProjectTask) {
        let session = session(for: task)
        if task.assignee != session.agent.id {
            perform { try $0.handOff(task.id, to: session.agent.id, note: "") }
            session.startFresh()
        }
        setStatus(.running, of: task)
        session.ask(question, files: files)
    }

    /// Hands the task with its history to `agent` and sets it to work, with the note as its first instruction.
    func handOff(_ task: ProjectTask, to agent: AgentProfile, note: String, byAgent: Bool = false) {
        if agent.id == "lead" { resetReports(of: task) }
        let session = session(for: task)
        perform { try $0.handOff(task.id, to: agent.id, note: note) }
        session.agent = agent
        session.startFresh()
        setStatus(.running, of: task)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        session.ask(note.isEmpty ? String(localized: "Take over this task: look at what was done and carry on.") : note, byAgent: byAgent)
    }

    /// Follows the session: waiting while it asks the user, running again once answered.
    func approvalChanged(_ isWaiting: Bool, for task: ProjectTask) {
        guard let current = self.task(task.id) else { return }
        if isWaiting, current.status == .running {
            setStatus(.waiting, of: current)
            if case .automation = current.source {
                Notifier.post(title: current.title, body: String(localized: "An agent asks to go on."), needsYou: true)
            }
        }
        if !isWaiting, current.status == .waiting, sessions[task.id]?.isRunning == true { setStatus(.running, of: current) }
    }

    /// Writes each repository's working copy as a git tree before an agent's turn, kept on the task to bring back.
    private func checkpoint(_ taskID: ProjectTask.ID) async {
        let host = ProjectHosts.host(for: project)
        var trees: [String: String] = [:]
        for folder in ProjectHosts.folders(of: project) {
            if let tree = await Checkpoints.snapshot(folder, on: host) { trees[folder] = tree }
        }
        guard !trees.isEmpty else { return }
        // A turn that changed nothing leaves the same trees: the checkpoint before it already keeps them.
        let last = (entries[taskID] ?? perform({ try $0.entries(of: taskID) }) ?? []).last { if case .checkpoint = $0.kind { true } else { false } }
        if case .checkpoint(let kept)? = last?.kind, kept == trees { return }
        perform { try $0.append(TaskEntry(taskID: taskID, kind: .checkpoint(trees: trees))) }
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

    private func keep(_ turn: AgentSession.Turn, of taskID: ProjectTask.ID) {
        changes.refresh()
        // An automation's work tells the user when it is done or needs them; theirs they see themselves.
        if let task = self.task(taskID), case .automation = task.source {
            Notifier.post(title: task.title, body: turn.errorMessage ?? turn.transcript.text, needsYou: turn.errorMessage != nil)
        }
        let steps = turn.transcript.steps.map { $0.subject.isEmpty ? $0.tool : "\($0.tool) \($0.subject)" }
        perform { try $0.append(TaskEntry(taskID: taskID, kind: .turn(agentID: turn.agentID, prompt: turn.question, answer: turn.transcript.text, steps: steps, error: turn.errorMessage))) }
        guard let task = perform({ try $0.task(taskID) }) ?? nil else { return }
        if task.status == .running || task.status == .waiting {
            setStatus(turn.errorMessage == nil ? .review : .waiting, of: task)
        }
        if turn.agentID == "lead" {
            // A goal stays at work while the tasks @lead gave out are.
            if turn.errorMessage == nil, (perform({ try $0.subtasks(of: taskID) }) ?? []).contains(where: { $0.status == .running || $0.status == .waiting }) {
                setStatus(.running, of: task)
            }
            deliverReports(to: taskID)
        } else if let parentID = task.parentID, let goal = perform({ try $0.task(parentID) }) ?? nil, goal.assignee == "lead" {
            report(task.report(agent: turn.agentID, answer: turn.transcript.text, error: turn.errorMessage), to: goal)
        }
    }

    // MARK: Where the project runs

    /// A command-line agent's place: in a sandbox project its own sandbox of its kit over the same
    /// repositories, made the first time; in an Apple container the container itself, if the agent is installed
    /// there; elsewhere the project's host, where it only reads.
    func cliPlace(_ agent: CLIAgent, note: @escaping @MainActor (String) -> Void) async throws -> (host: any ProjectHost, folder: String, freely: Bool) {
        guard let folder = ProjectHosts.folders(of: project).first else { throw HostFailure(String(localized: "The project has no repository.")) }
        if project.environment.kind == .container { return (ProjectHosts.host(for: project), folder, true) }
        guard project.environment.kind == .sandbox else { return (ProjectHosts.host(for: project), folder, false) }
        let sandbox = ProjectSandbox(project: project, agentKit: agent.kit)
        if try await sandbox.state() == .notCreated {
            note(String(localized: "Creating \(agent.name)’s sandbox…"))
            try await DockerSandboxes.startDaemon()
            try await sandbox.create { _ in }
        }
        return (SandboxHost(name: sandbox.name), sandbox.hostFolders[0].path(percentEncoded: false), true)
    }

    /// The built-in tools that don't touch the project's files, and the file and shell tools of its host.
    func hostTools(for task: ProjectTask? = nil) -> [any AgentKit.Tool] {
        let place: HostTools.Place = switch project.environment {
        case .local: .local
        case .ssh: .ssh
        case .sandbox, .container: .sandbox
        }
        let host = HostTools(host: ProjectHosts.host(for: project), place: place, folders: ProjectHosts.folders(of: project))
        let runTools = RunTools(controller: AgentRunController(runs: runs), isSandbox: place == .sandbox)
        let debugTools = DebugTools(
            controller: AgentDebugController(debugger: debugger, runs: runs),
            root: ProjectHosts.folders(of: project).first ?? "/", isSandbox: place == .sandbox
        )
        // Simulators are on this Mac whatever the project's place, for apps built here or through Xcode.
        // Builds go into the task's own DerivedData; a project elsewhere is built from a copy on this Mac.
        let key = task.map { XcodeTools.TaskKey(id: "\($0.id)", title: $0.title) }
        let xcode = XcodeTools(task: key, root: project.environment.kind == .local ? ProjectHosts.folders(of: project).first : nil)
        let simulators = SimulatorTools.isAvailable
            ? SimulatorTools(axe: ToolUpdates.axe.installed?.executable).all + DeviceTools().all + xcode.all : []
        let android = AndroidTools.available()?.all ?? []
        return BuiltinTools.all().filter { !HostTools.names.contains($0.spec.name) } + host.all + runTools.all + debugTools.all + simulators + android
    }

    /// Where the project is, for the agent's instructions.
    private func workplaceText() -> String? {
        let folders = ProjectHosts.folders(of: project)
        guard !folders.isEmpty else { return nil }
        let place = switch project.environment {
        case .local: "on this Mac"
        case .ssh(let host, _): "on the SSH host \(host); your file and shell tools work there"
        case .sandbox: "in a Docker Sandbox; your file and shell tools work inside it, and only its copy changes"
        case .container: "in an Apple container, a Linux VM of its own; your file and shell tools work inside it, and only its copy changes"
        }
        if folders.count == 1 {
            return "The project is \(place), in \(folders[0]). Work there unless asked otherwise."
        }
        let list = folders.map { "- \(($0 as NSString).lastPathComponent): \($0)" }.joined(separator: "\n")
        return "The project is \(place) and spans these repositories; the first is the main one, where relative paths start:\n\(list)"
    }

    // MARK: @lead

    /// `@lead`'s task tools for a goal; giving work starts that agent's session on the task.
    private func leadTools(for goalID: ProjectTask.ID) -> [any Tool] {
        guard let store, let goal = perform({ try $0.task(goalID) }) ?? nil else { return [] }
        return LeadTools(goal: goal, agents: agents.map(\.id), store: store) { [weak self] taskID, agent, note in
            await self?.dispatch(taskID, to: agent, note: note)
        }.all
    }

    private func dispatch(_ taskID: ProjectTask.ID, to agentID: String, note: String) -> String? {
        guard let task = perform({ try $0.task(taskID) }) ?? nil else { return String(localized: "The task is gone.") }
        guard let agent = agents.first(where: { $0.id == agentID }) else { return "No agent @\(agentID) on this project." }
        if sessions[taskID]?.isRunning == true { return "@\(task.assignee ?? agentID) is still working on this task; wait for its report." }
        watchEntries(of: taskID)
        handOff(task, to: agent, note: note)
        return nil
    }

    /// Sends `@lead` a report on one of its goal's tasks — now if it is free, after its turn if not.
    private func report(_ text: String, to goal: ProjectTask) {
        let count = (reportCounts[goal.id] ?? 0) + 1
        reportCounts[goal.id] = count
        guard count <= Self.reportLimit else {
            if count == Self.reportLimit + 1 {
                perform { try $0.append(TaskEntry(taskID: goal.id, kind: .handOff(from: "lead", to: "you", note: String(localized: "@lead stopped after \(Self.reportLimit) reports; look at the goal and give it back to @lead to go on.")))) }
                setStatus(.waiting, of: goal)
            }
            return
        }
        pendingReports[goal.id, default: []].append(text)
        deliverReports(to: goal.id)
    }

    private func deliverReports(to goalID: ProjectTask.ID) {
        guard var queue = pendingReports[goalID], !queue.isEmpty, let goal = perform({ try $0.task(goalID) }) ?? nil else { return }
        let session = session(for: goal)
        guard !session.isRunning, session.approval == nil else { return }
        let next = queue.removeFirst()
        pendingReports[goalID] = queue
        if let lead = agents.first(where: { $0.id == "lead" }) { session.agent = lead }
        ask(next, about: goal)
    }

    // MARK: Task sources

    static let syncInterval: Duration = .seconds(300)
    /// New items given to an agent in one sync at most; the rest wait in the queue.
    static let handOffLimit = 5

    /// Reads the project's enabled task sources and brings its tasks in step. The first time a source is read
    /// its items only queue up; after that, new ones go to the source's agent, if it has one.
    func syncSources() {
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
        let sources = project.taskSources.filter(\.isEnabled)
        guard !sources.isEmpty else { return }
        isSyncing = true
        let projectID = project.id
        Task {
            var handedOut = 0
            for source in sources {
                do {
                    let isFirst = try store.tasks(from: source.id, in: projectID).isEmpty
                    let result = try await TaskSourceSync.run(source, project: projectID, tasks: store, vault: vault, mcpServers: project.mcpServers)
                    sourceErrors[source.id] = nil
                    guard !isFirst, let handle = source.handTo, let agent = agents.first(where: { $0.id == handle }) else { continue }
                    for task in result.created where handedOut < Self.handOffLimit {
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
                syncSources()
            }
        }
    }

    /// Gives `@lead` a fresh count of reports when the user hands the goal back to it.
    func resetReports(of goal: ProjectTask) {
        reportCounts[goal.id] = 0
    }

    @discardableResult
    private func perform<T>(_ action: (TaskStore) throws -> T) -> T? {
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

/// The workspace of every project opened since AI Studio started, so switching projects keeps their sessions.
@MainActor
@Observable
final class TaskWorkspaces {
    private let store: TaskStore?
    private let usage: UsageStore?
    private var workspaces: [Project.ID: TaskWorkspace] = [:]

    let vault: any SecretVault

    init(store: TaskStore?, usage: UsageStore? = nil, vault: any SecretVault) {
        self.store = store
        self.usage = usage
        self.vault = vault
    }

    func workspace(for project: Project) -> TaskWorkspace {
        if let workspace = workspaces[project.id] {
            if workspace.project != project { workspace.project = project }
            return workspace
        }
        let workspace = TaskWorkspace(project: project, store: store, usage: usage, vault: vault)
        workspaces[project.id] = workspace
        return workspace
    }
}
