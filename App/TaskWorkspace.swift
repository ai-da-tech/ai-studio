#if !EDITOR_ONLY
import AgentClients
import Browsing
import AgentKit
import BuiltinTools
import Orchestration
import TaskSources
#endif
import Debugging
import Environments
import Foundation
import Observation
import SwiftUI
import Secrets
import Running
import Store
import SourceControl

/// A project while its page is open: what it runs and debugs, its languages, changes and Git — and in AI Studio its
/// tasks, the list and each opened task's history, kept in step with the database, and one agent session per task
/// (Studio/TaskWorkspaceTasks.swift). Giving a task to an agent, handing it on and its status go through there.
@MainActor
@Observable
final class TaskWorkspace {
    /// The folders the project page last read for this project, and what they were read for: its folders and
    /// environment. The page reads them again only when that changes.
    struct LoadedRoots {
        let key: String
        let folders: [String]
    }
    var loadedRoots: LoadedRoots?

    /// Saves the project when one of its pages changes it (the chat's model for a team member).
    var saveProject: ((Project) -> Bool)?
    /// The other projects' workspaces, to pass a task on to one.
    weak var hub: TaskWorkspaces?
    /// Kept current when the project is edited.
    var project: Project {
        didSet {
            #if !EDITOR_ONLY
            mcp.update(servers: SharedMCP.shared.servers(for: project), workingDirectory: project.localFolders.first)
            if project.taskSources != oldValue.taskSources { syncSources() }
            #endif
            runs.terminalTarget(project, vault: vault)
        }
    }
    #if !EDITOR_ONLY
    /// The project's MCP servers and their tools.
    let mcp: ProjectMCP
    /// The Databases page: the project's databases, through its MCP servers.
    let databases = ProjectDatabases()
    /// The Kubernetes page: the clusters of the project's Kubernetes MCP servers.
    let kubernetes = ProjectKubernetes()
    #endif
    /// What the project can run, and its runs.
    let runs: ProjectRuns
    /// Its launch.json configurations, breakpoints and debug sessions.
    let debugger: ProjectDebugger

    func stopProjectProcesses() -> [Task<Void, Never>] {
        let languageStop = languages.stopAll()
        for run in runs.sessions { run.stop() }
        var pending = debugger.sessions.compactMap { run in
            run.stop()
            return run.stopping
        }
        if let languageStop { pending.append(languageStop) }
        return pending
    }
    /// Where the project's Flutter apps run and debug.
    let flutter: FlutterTargets
    /// Completions, definitions and problems from the project's language servers.
    let languages = ProjectLanguages()

    #if EDITOR_ONLY
    // Several windows may display the same workspace. Keep unsaved buffers when the last one leaves.
    @ObservationIgnored private var editorWindows = Set<UUID>()

    func attachEditor(_ id: UUID) { editorWindows.insert(id) }

    func detachEditor(_ id: UUID) {
        guard editorWindows.remove(id) != nil, editorWindows.isEmpty else { return }
        languages.stopAll()
    }
    #endif
    /// What has changed in its repositories, read again after each agent's turn.
    let changes = ProjectChanges()
    /// Its repositories' branches and the merge or rebase waiting, for the Git tab.
    let git: ProjectGit
    let gitDraft = GitDraft()
    let vault: any SecretVault
    /// Where tasks and spend are kept; none in the editor.
    let store: TaskStore?
    let usage: UsageStore?
    #if !EDITOR_ONLY
    var tasks: [ProjectTask] = [] {
        didSet { indexTasks() }
    }
    private(set) var waitingCount = 0
    /// The tasks by id and by parent, built once each time the list changes: the board and the sidebar look tasks
    /// and subtasks up for every row in every pass, and a scan of the list for each made switching projects crawl.
    @ObservationIgnored var tasksByID: [ProjectTask.ID: ProjectTask] = [:]
    @ObservationIgnored var tasksByParent: [ProjectTask.ID: [ProjectTask]] = [:]

    private func indexTasks() {
        waitingCount = tasks.count(where: { $0.status == .waiting })
        let hierarchyChanged = tasks.count != tasksByID.count || tasks.contains { tasksByID[$0.id]?.parentID != $0.parentID }
        if hierarchyChanged {
            spendVersion += 1
        }
        tasksByID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        tasksByParent = Dictionary(grouping: tasks.filter { $0.parentID != nil }) { $0.parentID! }
            .mapValues { $0.sorted { $0.createdAt < $1.createdAt } }
        if hierarchyChanged { refreshTaskModes() }
        // Lead acceptance and tracker sync can close tasks directly in the store.
        for (id, session) in sessions where tasksByID[id]?.status == .done {
            session.releaseCompletedTask()
        }
    }
    /// The tracker the board and the sidebar show tasks of — "GitLab", "Jira", "" for AI Studio's own — or nil
    /// for all of them.
    var trackerFilter: String?
    var entries: [ProjectTask.ID: [TaskEntry]] = [:]
    var errorMessage: String?
    /// Whether the task sources are being read now, and what went wrong the last time, by source.
    var isSyncing = false
    /// Asked to read the sources while reading them: once more when this round is over.
    @ObservationIgnored var syncsAgain = false
    var sourceErrors: [TaskSourceConfig.ID: String] = [:]
    /// Counts each task's status changes in AI Studio, so only the last of a quick run of them reaches its tracker.
    @ObservationIgnored var statusChanges: [ProjectTask.ID: Int] = [:]
    var lastSync: Date?
    /// When each task source was last read, so that none is read more often than its interval.
    @ObservationIgnored var sourceReads: [UUID: Date] = [:]
    var syncLoop: Task<Void, Never>?
    /// The sandbox's blocked requests waiting for the user, when the project runs in one.
    let network = SandboxNetworkWatch()
    /// The browser the project's agents check their work in, made when one first opens a page.
    @ObservationIgnored var browserPage: BrowserPage?
    var sessions: [ProjectTask.ID: AgentSession] = [:]
    var deliveryCycles: [ProjectTask.ID: DeliveryCycle] = [:]
    #if !EDITOR_ONLY
    /// Automations' runs whose agent said the answer needs the user (`flag_for_user`), with why: the task waits in
    /// the Inbox instead of going to the Feed as done.
    @ObservationIgnored var flaggedForUser: [ProjectTask.ID: String] = [:]
    /// Automations' tasks whose run's own turn is under way: only that turn's answer may go to the Feed as done —
    /// one to the user's own message in the task is theirs to read, as in any task.
    @ObservationIgnored var automationTurns: Set<ProjectTask.ID> = []
    #endif
    /// Tasks whose agent finished while they weren't open: highlighted in the sidebar and on the board until opened.
    var finishedUnseen: Set<ProjectTask.ID> = []
    var failedTurns: Set<ProjectTask.ID> = []
    /// Tasks whose tracker items got comments since the user last opened them, with how many — kept across
    /// launches (the user, 2026-12-14: a task commented on in Jira should stand out).
    var trackerNews: [ProjectTask.ID: Int] = [:] {
        didSet {
            UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: trackerNews.map { ($0.key.uuidString, $0.value) }), forKey: Self.newsKey(project.id))
        }
    }
    /// One per project: each project's workspace keeps its own.
    static func newsKey(_ project: Project.ID) -> String { "TaskTrackerNews.\(project.uuidString)" }
    static func loadNews(_ project: Project.ID) -> [ProjectTask.ID: Int] {
        let stored = UserDefaults.standard.dictionary(forKey: newsKey(project)) as? [String: Int] ?? [:]
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }
    /// The task open on the Tasks page now; opening one takes its highlight off.
    var shownTask: ProjectTask.ID? {
        didSet {
            if let shownTask {
                finishedUnseen.remove(shownTask)
                if trackerNews[shownTask] != nil { trackerNews[shownTask] = nil }
            }
        }
    }
    @ObservationIgnored var historyReaders: [ProjectTask.ID: Int] = [:]
    /// Reports for `@lead` that wait while it is busy, by goal.
    var pendingReports: [ProjectTask.ID: [TaskReport]] = [:]
    @ObservationIgnored var deploymentReviews: [UUID: (turn: UUID, child: UUID, verification: String)] = [:]
    /// How many reports each goal has sent `@lead`, to stop a loop that never ends.
    var reportCounts: [ProjectTask.ID: Int] = [:]
    /// Reports per goal before `@lead` stops and asks the user to look.
    static let reportLimit = 20

    /// Bumped when spend is recorded, so what shows it reads it again.
    var spendVersion = 0
    /// Whether the project builds for Apple's platforms and Android, looked up once (see `platforms()`).
    @ObservationIgnored var platformsFound: (apple: Bool, android: Bool)?
    #endif

    init(project: Project, store: TaskStore?, usage: UsageStore? = nil, vault: any SecretVault) {
        self.project = project
        self.git = ProjectGit(projectID: project.id)
        #if !EDITOR_ONLY
        self.trackerNews = Self.loadNews(project.id)
        #endif
        self.store = store
        self.usage = usage
        #if !EDITOR_ONLY
        self.mcp = ProjectMCP(servers: SharedMCP.shared.servers(for: project), workingDirectory: project.localFolders.first, vault: vault)
        #endif
        self.runs = ProjectRuns(projectID: project.id)
        self.debugger = ProjectDebugger(projectID: project.id)
        self.flutter = FlutterTargets(projectID: project.id)
        debugger.flutterDevice = { [flutter] in flutter.chosen }
        // A project elsewhere: what only the Mac runs is debugged on a copy of its working copy here.
        if project.environment.kind != .local {
            let project = project
            let copy: @Sendable (String) async throws -> String = { folder in try await MacBuildCopy.copy(of: folder, for: project, task: "project") ?? folder }
            debugger.macCopy = copy
            runs.macCopy = copy
        }
        self.vault = vault
        runs.terminalTarget(project, vault: vault)
        #if !EDITOR_ONLY
        // The servers for every project, changed on the Tools page.
        SharedMCP.shared.listen { [weak self] in
            guard let self else { return }
            mcp.update(servers: SharedMCP.shared.servers(for: project), workingDirectory: project.localFolders.first)
        }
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
        if !UserDefaults.standard.bool(forKey: "StudioDemo") {
            _ = try? store.interruptRunning(in: project.id)
            closeLeftBackgroundSubtasks()
        }
        syncLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.syncSources()
                try? await Task.sleep(for: Self.syncInterval)
            }
        }
        Task { [weak self, projectID = project.id] in
            do {
                for try await tasks in store.changes(in: projectID) {
                    // The store speaks after every write to its tasks — a sync, an entry — mostly with nothing
                    // changed; a real change moves the board's cards and the sidebar's rows rather than jumping.
                    guard let self, self.tasks != tasks else { continue }
                    let waiting = tasks.filter { $0.status == .waiting }.map(\.id)
                    let failed = await Task.detached(priority: .utility) { try? store.failedTurns(in: waiting) }.value
                    withAnimation(.snappy) {
                        self.tasks = tasks
                        self.failedTurns = failed ?? []
                    }
                    #if DEBUG
                    // `-StudioTrackerNews YES` marks the tasks as commented on in their trackers, for screenshots.
                    if UserDefaults.standard.bool(forKey: "StudioTrackerNews"), self.trackerNews.isEmpty {
                        for (index, task) in tasks.enumerated() where task.id != self.shownTask { self.trackerNews[task.id] = index % 3 + 1 }
                    }
                    #endif
                }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
        #endif
    }
}

/// The workspace of every project opened since AI Studio started, so switching projects keeps their sessions.
@MainActor
@Observable
final class TaskWorkspaces {
    let store: TaskStore?
    private let usage: UsageStore?
    private(set) var workspaces: [Project.ID: TaskWorkspace] = [:]

    let vault: any SecretVault

    init(store: TaskStore?, usage: UsageStore? = nil, vault: any SecretVault) {
        self.store = store
        self.usage = usage
        self.vault = vault
    }

    /// Saves a project changed from inside one of its pages, as the project list does; true when it was.
    var saveProject: ((Project) -> Bool)?
    /// Every project, for passing a task on to another.
    var projects: () -> [Project] = { [] }

    func workspace(for project: Project) -> TaskWorkspace {
        if let workspace = workspaces[project.id] {
            if workspace.project != project { workspace.project = project }
            return workspace
        }
        let workspace = TaskWorkspace(project: project, store: store, usage: usage, vault: vault)
        workspace.saveProject = { [weak self] in self?.saveProject?($0) ?? false }
        workspace.hub = self
        workspaces[project.id] = workspace
        return workspace
    }

    /// A project removed from AI Studio: its trackers are no longer read with the user's tokens, its agents stop,
    /// and its workspace goes — it stayed until the app quit (the check of 2026-12-16).
    func forget(_ id: Project.ID) {
        guard let workspace = workspaces.removeValue(forKey: id) else { return }
        _ = workspace.stopProjectProcesses()
        #if !EDITOR_ONLY
        workspace.syncLoop?.cancel()
        for session in workspace.sessions.values { session.discardConversation() }
        #endif
    }
}
