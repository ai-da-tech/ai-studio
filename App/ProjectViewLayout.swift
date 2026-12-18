#if !EDITOR_ONLY
import AgentKit
import MCPKit
import TaskSources
#endif
import AppKit
import CodeEditing
import Debugging
import Environments
import Running
import LanguageServers
import Store
import StudioArt
import SwiftUI

/// The project page's layouts and side panels, and what it adds to the project: folders, servers, task sources.
extension ProjectView {
    /// Finds the repositories' folders on the project's host — `~` as the host's home — and checks that the
    /// host answers, so the panel can say why when it doesn't.
    func loadRoots() async {
        let host = ProjectHosts.host(for: project)
        files.host = host
        let debugger = workspace.debugger
        let languages = workspace.languages
        languages.host = host
        let changes = workspace.changes
        files.changed = { languages.changed($0, text: $1) }
        files.saved = {
            debugger.saved($0)
            languages.saved($0, text: $1)
            changes.refresh(quietly: true)
        }
        files.beforeSave = { url, text in
            let defaults = UserDefaults.standard
            guard defaults.bool(forKey: EditorSettings.Key.formatOnSave) else { return nil }
            let tab = defaults.object(forKey: EditorSettings.Key.tabWidth) as? Int ?? EditorSettings.Defaults.tabWidth
            return await languages.format(url, text: text, tabSize: tab, insertSpaces: !defaults.bool(forKey: EditorSettings.Key.indentWithTabs))
        }
        var folders = ProjectHosts.folders(of: project)
        guard !folders.isEmpty else {
            fileRoots = []
            rootsError = nil
            return
        }
        // Back to a project whose folders were read already: its changes, Git, runs and debugger kept theirs in its
        // workspace, so switching between projects doesn't read them all again.
        let key = folders.joined(separator: "\n") + "\n" + String(describing: project.environment)
        if let loaded = workspace.loadedRoots, loaded.key == key {
            let roots = loaded.folders.map { URL(filePath: $0, directoryHint: .isDirectory) }
            if fileRoots != roots {
                fileRoots = roots
                fileIndex = []
            }
            if rootsError != nil { rootsError = nil }
            return
        }
        loadingRoots = true
        defer { loadingRoots = false }
        do {
            if folders.contains(where: { $0.hasPrefix("~") }) {
                let home = try await host.run("printf %s \"$HOME\"", in: "/", timeout: .seconds(30)).output
                folders = folders.map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
            }
            _ = try await host.list(folders[0])
            // A clone made before its repository's ignored `.vscode/` was brought along.
            // A sandbox stops by itself half a minute after its last session, and what a run left in it with it.
            if let sandbox = host as? SandboxHost { SandboxKeepAlive.shared.hold(sandbox.name) }
            if host is SandboxHost {
                await WorkspaceSettings.bring(folders, to: host)
                // Go's private modules as this Mac downloaded them, in the background: the first build there needs them.
                let repositories = folders
                Task.detached {
                    await GoPrivateModules.bring(to: host)
                    await PubGitPackages.bring(repositories, to: host)
                }
            }
            // Another project chosen meanwhile: its folders, read at once from its workspace, stay on the page.
            guard !Task.isCancelled else { return }
            fileRoots = folders.map { URL(filePath: $0, directoryHint: .isDirectory) }
            fileIndex = []
            languages.folders = folders
            rootsError = nil
            workspace.changes.configure(host: host, roots: folders)
            let changes = workspace.changes
            workspace.git.changed = { [weak changes] in changes?.refresh() }
            workspace.git.configure(host: host, roots: folders)
            #if !EDITOR_ONLY
            Task { await addGitHubServer(folders: folders, host: host) }
            // What the project builds for, so its agents get only the device tools it needs.
            Task { await workspace.learnPlatforms() }
            #endif
            await workspace.runs.reload(host: host, folders: folders)
            await workspace.debugger.reload(host: host, folders: folders, runs: workspace.runs.configurations)
            workspace.loadedRoots = TaskWorkspace.LoadedRoots(key: key, folders: folders)
            workspace.runs.afterSave = { [weak debugger = workspace.debugger, weak runs = workspace.runs] in
                guard let debugger, let runs else { return }
                await debugger.reload(host: host, folders: folders, runs: runs.configurations)
            }
            #if DEBUG && !EDITOR_ONLY
            // `-StudioCodeGraph <file>`: runs the code graph tools' calls listed in the file — a line each,
            // `tool<TAB>JSON arguments` — and writes their answers next to it, `.out`, for checking them without an agent.
            if let list = UserDefaults.standard.string(forKey: "StudioCodeGraph"), let calls = try? String(contentsOfFile: list, encoding: .utf8) {
                let tools = workspace.codeGraphTools()
                Task {
                    var out = ""
                    for line in calls.split(separator: "\n") {
                        let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                        guard parts.count == 2, let tool = tools.first(where: { $0.spec.name == parts[0] }),
                              let arguments = try? JSONDecoder().decode(JSONValue.self, from: Data(parts[1].utf8)) else { continue }
                        let started = Date.now
                        let result = try? await tool.call(arguments)
                        out += "## \(parts[0]) \(parts[1]) — \(String(format: "%.1f", Date.now.timeIntervalSince(started))) s\(result?.isError == true ? " ERROR" : "")\n\(result?.content ?? "nil")\n\n"
                        try? out.write(toFile: list + ".out", atomically: true, encoding: .utf8)
                    }
                    out += "folders: \(workspace.languages.folders)\nhost: \(type(of: workspace.languages.host))\nstatus: \(workspace.languages.status)\n"
                    try? (out + "DONE\n").write(toFile: list + ".out", atomically: true, encoding: .utf8)
                }
            }
            #endif
            #if DEBUG
            // `-StudioRun <name>` runs that configuration once found, for screenshots.
            if let name = UserDefaults.standard.string(forKey: "StudioRun"), let configuration = workspace.runs.configurations.first(where: { $0.name == name }) {
                workspace.runs.run(configuration)
            }
            // `-StudioBreakpoint <file in the repository>:<line>` sets a breakpoint; `-StudioDebug <name>` starts
            // that debug configuration.
            if let mark = UserDefaults.standard.string(forKey: "StudioBreakpoint"), let colon = mark.lastIndex(of: ":"), let line = Int(mark[mark.index(after: colon)...]) {
                let path = (folders[0] as NSString).appendingPathComponent(String(mark[..<colon]))
                if workspace.debugger.breakpoints[path]?.contains(line) != true { workspace.debugger.toggleBreakpoint(path, line: line) }
            }
            if let name = UserDefaults.standard.string(forKey: "StudioDebug") {
                workspace.runs.panelTab = .debug
                workspace.runs.showsPanel = true
                workspace.debugger.start(name, runs: workspace.runs)
            }
            // `-StudioSoak <rounds>`: each round opens a terminal that prints 50 000 lines and closes it, then debugs
            // `-StudioSoakDebug <name>` to its end, for watching memory over a long session; "soaked" when done.
            let soak = UserDefaults.standard.integer(forKey: "StudioSoak")
            if soak > 0 {
                Task {
                    workspace.runs.showTerminal()
                    for round in 1...soak {
                        let terminal = workspace.runs.terminals.open(name: "soak \(round)", launch: ProcessLaunch(
                            executable: "/bin/sh", arguments: ["-c", "seq 1 50000; sleep 1"], directory: folders.first))
                        try? await Task.sleep(for: .seconds(4))
                        workspace.runs.terminals.close(terminal)
                        var debugged = "-"
                        if let name = UserDefaults.standard.string(forKey: "StudioSoakDebug") {
                            do {
                                let run = try await workspace.debugger.launch(name, runs: workspace.runs)
                                for _ in 0..<150 where run.isLive { try? await Task.sleep(for: .milliseconds(200)) }
                                debugged = "\(run.state)"
                            } catch {
                                debugged = "failed: \(error.localizedDescription)"
                            }
                        }
                        soakReport("round \(round): terminals \(workspace.runs.terminals.sessions.count), debug \(debugged)")
                    }
                    soakReport("soaked")
                }
            }
            #endif
        } catch {
            guard !Task.isCancelled else { return }
            fileRoots = []
            rootsError = error.localizedDescription
            workspace.loadedRoots = nil
        }
    }

    // MARK: Layouts

    /// What the middle shows: the open tab, but only tasks on the Tasks side of Tasks | Code.
    var shownTab: Tab {
        layout == .modes && mode == .agents ? .tasks : activeTab
    }

    /// The tab bar shows in every layout but the Tasks side of Tasks | Code.
    var showsTabBar: Bool {
        !mode.isResource && (layout != .modes || mode == .editor) && (showsTasksTab || !files.urls.isEmpty || (hasGit && workspace.git.showsPage))
    }

    /// The first tab: the task or the board in One Bar, the board in IDE; Tasks | Code keeps tasks to its Tasks side.
    var showsTasksTab: Bool {
        layout != .modes
    }

    /// The project: its tasks, or its code with the side panel; Git, a database or a cluster, picked at the
    /// project's bottom, stands in the code's place with its own panel (docs/DESIGN.md).
    var layoutBody: some View { projectLayout }

    /// What the middle shows: Git, Databases or Kubernetes when one is picked, otherwise the tasks or the code.
    @ViewBuilder var middle: some View {
        switch mode {
        #if !EDITOR_ONLY
        case .databases:
            DatabasesPage(model: workspace.databases, mcp: workspace.mcp, addServer: addServer, removeServer: removeServer(named:))
        case .team:
            TeamPage(workspace: workspace, project: project, save: savePeopleTeams) { id in
                taskID = id
                mode = .agents
                if layout != .ide { activeTab = .tasks }
            }
        case .kubernetes:
            KubernetesPage(model: workspace.kubernetes, mcp: workspace.mcp, editProject: edit, contextsChanged: allowKubeContexts,
                           removeContext: removeKubeContext, allowChanges: allowKubeChanges)
                // An ExternalSecret's keys open on the Vault page.
                .environment(\.vaultLinks, VaultLinks(entries: workspace.mcp.vaultConnections()) { name, path in
                    mode = .databases
                    workspace.databases.revealVault(name, path: path)
                })
        #endif
        default:
            center
        }
    }

    /// A task made from the Git page — a commit's or a branch's — opened on Tasks; AI Studio Code has none.
    var newTaskFromGit: ((String, String) -> Void)? {
        #if EDITOR_ONLY
        nil
        #else
        { title, details in
            if let task = workspace.create(title: title, details: details) {
                taskID = task.id
                mode = .agents
            }
        }
        #endif
    }

    @ViewBuilder var projectLayout: some View {
        switch layout {
        case .unified:
            RememberedSplit(storageKey: "ProjectPanelFraction", minLeading: 420, minTrailing: 240,
                            panel: .trailing, hidesTrailing: !showsSidePanel) {
                centerWithRuns
            } trailing: {
                if showsSidePanel { sidePanel }
            }
        case .modes where mode == .agents:
            centerWithRuns
        case .modes, .ide:
            // Keep the Git diff and history mounted when switching tabs folds the file tree.
            if filesOnRight {
                RememberedSplit(storageKey: "ProjectTreeFractionRight", minLeading: 560, minTrailing: 200,
                                panel: .trailing, hidesTrailing: !showsSidePanel) {
                    codeWithChat
                } trailing: {
                    if showsSidePanel { sidePanel }
                }
            } else {
                RememberedSplit(storageKey: "ProjectTreeFraction", minLeading: 200, minTrailing: 560,
                                panel: .leading, hidesLeading: !showsSidePanel) {
                    if showsSidePanel { sidePanel }
                } trailing: {
                    codeWithChat
                }
            }
        }
    }

    /// The editor with the runs under it, and the chosen task's chat beside it.
    @ViewBuilder var codeWithChat: some View {
        #if EDITOR_ONLY
        centerWithRuns
        #else
        if showsChat, chosenTask != nil {
            RememberedSplit(storageKey: "ProjectChatFraction", minLeading: 360, minTrailing: 300, defaultFraction: 0.34) {
                centerWithRuns
            } trailing: {
                chatColumn
            }
        } else {
            centerWithRuns
        }
        #endif
    }

    var chosenTask: ProjectTask? { (taskID ?? (mode == .editor ? codeTask : nil)).flatMap(chosenTask) }

    func chosenTask(_ id: ProjectTask.ID) -> ProjectTask? {
        #if EDITOR_ONLY
        nil
        #else
        workspace.task(id)
        #endif
    }

    #if !EDITOR_ONLY

    /// Adds a task source to the project and saves it; the workspace reads it at once.
    /// An Atlassian server knows the site, the account and the token: its Jira issues come in as tasks without
    /// a second setup. A Jira source the user turned off stays off.
    func addSuggestedJira() {
        if let jira = TaskSourceSync.suggestedJira(from: project.mcpServers, besides: project.taskSources) { addSource(jira) }
    }

    /// A cluster made or deleted on the Kubernetes page: when the project's first Kubernetes server lists the
    /// contexts it may use, the new one joins them and the deleted one leaves. With no list it sees them all already.
    /// Contexts that joined the kubeconfig join the first server that lists its contexts; those that left it leave
    /// every server that lists them. A server listing none allows every context but production ones already.
    func allowKubeContexts(added: [String], removed: [String]) {
        var edited = project
        var addedTo = false
        for index in edited.mcpServers.indices {
            guard edited.mcpServers[index].readsKubernetes, case .stdio(let command, let args, var env) = edited.mcpServers[index].transport else { continue }
            let allowed = Self.kubeList(env["KUBE_CONTEXTS_ALLOWED"])
            guard !allowed.isEmpty else { continue }
            var next = allowed.filter { !removed.contains($0) }
            if !addedTo { next += added.filter { !next.contains($0) && !removed.contains($0) }; addedTo = true }
            guard next != allowed, !next.isEmpty else { continue }
            env["KUBE_CONTEXTS_ALLOWED"] = next.joined(separator: ", ")
            edited.mcpServers[index].transport = .stdio(command: command, args: args, env: env)
        }
        if edited != project { _ = projects.update(edited) }
    }

    /// Takes one context out of the server it came through, by the server's name — not the project's first
    /// Kubernetes server, which moved contexts between servers (the user, 2026-12-14). A server listing none gets
    /// the rest of those it showed; a server left with none goes, since none listed would allow them all.
    func removeKubeContext(server name: String, context: String, shown: [String]) {
        var edited = project
        guard let index = edited.mcpServers.firstIndex(where: { $0.name == name }),
              case .stdio(let command, let args, var env) = edited.mcpServers[index].transport else { return }
        let listed = Self.kubeList(env["KUBE_CONTEXTS_ALLOWED"])
        let next = (listed.isEmpty ? shown : listed).filter { $0 != context }
        if next.isEmpty {
            edited.mcpServers.remove(at: index)
        } else {
            env["KUBE_CONTEXTS_ALLOWED"] = next.joined(separator: ", ")
            if env["KUBE_CONTEXT"] == context { env["KUBE_CONTEXT"] = nil }
            edited.mcpServers[index].transport = .stdio(command: command, args: args, env: env)
        }
        _ = projects.update(edited)
    }

    static func kubeList(_ text: String?) -> [String] {
        (text ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
    }

    /// Lets the project's Kubernetes servers change the cluster (`READ_ONLY_MODE=false`) — scale, restart, delete,
    /// Helm — or makes them read only again; asked for on the Kubernetes page itself.
    func allowKubeChanges(_ allow: Bool) {
        var edited = project
        for index in edited.mcpServers.indices {
            guard edited.mcpServers[index].readsKubernetes, case .stdio(let command, let args, var env) = edited.mcpServers[index].transport else { continue }
            env["READ_ONLY_MODE"] = allow ? "false" : "true"
            edited.mcpServers[index].transport = .stdio(command: command, args: args, env: env)
        }
        _ = projects.update(edited)
    }

    /// The project's teams of people as the Team page left them.
    func savePeopleTeams(_ teams: [PeopleTeam]) {
        var edited = project
        edited.peopleTeams = teams
        _ = projects.update(edited)
    }

    /// A server added on a resource page, as Edit Project → MCP servers adds it; the workspace connects it at once.
    func addServer(_ server: MCPServerConfig) {
        var edited = project
        edited.mcpServers.append(server)
        _ = projects.update(edited)
    }

    /// A server taken out of the project on a resource page; what it reaches is left alone.
    func removeServer(named name: String) {
        var edited = project
        edited.mcpServers.removeAll { $0.name == name }
        _ = projects.update(edited)
    }

    func addSource(_ kind: TaskSourceConfig.Kind) {
        var edited = project
        edited.taskSources.append(TaskSourceConfig(kind: kind))
        _ = projects.update(edited)
    }
    #endif

    /// Adding a folder from the Files panel, where the project's files are on this Mac.
    var folderAdding: (() -> Void)? {
        project.environment == .local ? { addFolder() } : nil
    }

    /// A folder added from the Files panel, as the project's settings add it: a folder of several repositories
    /// adds each of them.
    func addFolder() {
        guard let folder = projects.chooseFolder(prompt: String(localized: "Add")) else { return }
        var edited = project
        for repository in ProjectStore.repositories(in: folder)
        where !edited.repositories.contains(where: { $0.source == repository.source }) {
            edited.repositories.append(repository)
        }
        guard edited.repositories != project.repositories else { return }
        _ = projects.update(edited)
    }

    /// A repository taken out of the project from the Files panel; its working copy stays.
    func removeRepository(_ root: URL) {
        var edited = project
        edited.repositories.removeAll { FileTree.key(URL(filePath: $0.path, directoryHint: .isDirectory)) == FileTree.key(root) }
        guard edited.repositories != project.repositories else { return }
        _ = projects.update(edited)
    }

    /// The first Flutter app in the folders, three levels down at most (`apps/frontend`): a pubspec.yaml that
    /// depends on the Flutter SDK, beside a lib/main.dart.
    /// The Flutter app found in each set of folders, nil inside when there is none.
    @MainActor static var flutterApps: [[URL]: URL?] = [:]

    nonisolated static func flutterApp(in roots: [URL]) async -> URL? {
        let skipped: Set<String> = ["node_modules", "build", "Pods", "ios", "android", "macos", "linux", "windows", "web"]
        func search(_ folder: URL, depth: Int) -> URL? {
            let pubspec = folder.appending(path: "pubspec.yaml")
            if FileManager.default.fileExists(atPath: folder.appending(path: "lib/main.dart").path(percentEncoded: false)),
               let text = try? String(contentsOf: pubspec, encoding: .utf8),
               text.range(of: #"(?m)^\s+sdk:\s*flutter"#, options: .regularExpression) != nil {
                return folder
            }
            guard depth > 0, let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where !skipped.contains(item.lastPathComponent) && (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if let found = search(item, depth: depth - 1) { return found }
            }
            return nil
        }
        for root in roots { if let found = search(root, depth: 3) { return found } }
        return nil
    }

    /// How many files each repository has changed, by its root.
    var changeCounts: [String: Int] {
        Dictionary(workspace.changes.repositories.map { ($0.root, $0.files.count) }, uniquingKeysWith: { first, _ in first })
    }

    #if !EDITOR_ONLY
    /// The chosen task's chat beside the code. Tasks are made and chosen in one place — Tasks — so without a
    /// task chosen the column isn't there.
    var chatColumn: some View {
        VStack(spacing: 0) {
            if let task = chosenTask {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").foregroundStyle(.secondary)
                    Text(verbatim: task.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button { taskID = nil; codeTask = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Close the task’s chat")
                        .accessibilityLabel("Close the task’s chat")
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                TaskDetail(task: task, workspace: workspace, open: { taskID = $0 })
                    .id(task.id)
            }
        }
        .frame(maxHeight: .infinity)
    }
    #endif

    /// The terminal in the bottom panel, or the panel hidden when the terminal is what it shows.
    func toggleTerminal() {
        withAnimation(.snappy) {
            if workspace.runs.showsPanel, workspace.runs.panelTab == .terminal {
                workspace.runs.showsPanel = false
            } else {
                workspace.runs.showTerminal()
            }
        }
    }

    /// The pages this project has: Git where its folders are repositories, Databases where its MCP servers reach
    /// a database, storage or a broker, Kubernetes where one reaches a cluster.
    var hasGit: Bool { !workspace.git.summaries.isEmpty }
    #if EDITOR_ONLY
    var hasDatabases: Bool { false }
    var hasKubernetes: Bool { false }
    var hasTeam: Bool { false }
    #else
    /// Teams of people are read through a source of issues, any tracker's.
    var hasTeam: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return true }
        #endif
        return project.taskSources.contains(where: TeamTrackers.follows)
    }
    var hasDatabases: Bool { workspace.mcp.reachesDatabases() }
    var hasKubernetes: Bool { !workspace.mcp.kubeTargets().isEmpty }
    #endif

    /// The icons along the project's bottom: its tasks and its code, then Git where its folders are repositories,
    /// Databases where its MCP servers reach a database, storage or a broker, Kubernetes where one reaches a cluster.
    var dockItems: [ProjectDock.Item] {
        var items: [ProjectDock.Item] = []
        // The other layouts show the tasks and the code together: only what stands in their place.
        if layout == .modes {
            #if !EDITOR_ONLY
            items.append(.init(mode: .agents, symbol: "checklist", title: "Tasks", detail: "The Kanban and the tasks’ chats (⇧⌘B)"))
            #endif
            items.append(.init(mode: .editor, symbol: "chevron.left.forwardslash.chevron.right", title: "Code", detail: "Files, the editor, running and debugging"))
        }
        if hasDatabases { items.append(.init(mode: .databases, symbol: "cylinder.split.1x2", title: "Databases", detail: "As the project’s MCP servers reach them")) }
        if hasKubernetes { items.append(.init(mode: .kubernetes, symbol: "helm", title: "Kubernetes", detail: "The project’s clusters")) }
        if hasTeam { items.append(.init(mode: .team, symbol: "person.3", title: "Team", detail: "Your teams’ issues in their tracker: who has what, what needs a look")) }
        return items
    }

    /// Git, Databases and Kubernetes have their own panel where the side panel stands; it comes back with the code.
    var showsSidePanel: Bool {
        !mode.isResource && (shownTab == .git ? showsGitFilesPanel : showsPanel)
    }

    /// Running and debugging belong to the code; Git, a database or a cluster has its own panel, which ⌥⌘0 shows.
    var showsRunning: Bool { layout != .modes || mode == .editor }
    private var navigatorTitle: LocalizedStringKey {
        switch mode {
        case .databases: "Connections"
        case .kubernetes: "Clusters"
        case .team: "Team"
        default: "Files"
        }
    }

    var showsPanelToggle: Bool { layout != .modes || mode != .agents }
    /// On Tasks with a task open, ⌥⌘0 is the task's panel — not while the board shows, the task gone.
    var showsTaskPanelToggle: Bool {
        #if EDITOR_ONLY
        false
        #else
        !showsPanelToggle && taskID.flatMap(workspace.task) != nil
        #endif
    }

    /// A page the project no longer has (its server removed) goes back to where the project was.
    func leaveMissingPage() {
        if !hasGit, workspace.git.showsPage {
            workspace.git.showsPage = false
            if activeTab == .git { activeTab = fallbackTab }
        }
        let missing = mode == .git || (mode == .databases && !hasDatabases) || (mode == .kubernetes && !hasKubernetes) || (mode == .team && !hasTeam)
        if missing { mode = modeBeforeGit.isResource ? Self.home : modeBeforeGit }
    }

    #if !EDITOR_ONLY
    /// GitHub's MCP server for a project whose repository is on GitHub, with AI Studio's GitHub token, and AI
    /// Studio's own GitHub Actions server beside it (CI's status, errors, slow jobs and stats for a period): each added
    /// once, so a server the user removes stays removed. The Actions server came later (2026-12-17), so it has its
    /// own mark and projects that already have GitHub's get it too.
    func addGitHubServer(folders: [String], host: any ProjectHost) async {
        let key = "GitHubServerAdded.\(project.id.uuidString)"
        let actionsKey = "GitHubActionsServerAdded.\(project.id.uuidString)"
        let wantsHosted = !UserDefaults.standard.bool(forKey: key) && !project.mcpServers.contains(where: MCPCatalog.isGitHubServer)
        let wantsActions = !UserDefaults.standard.bool(forKey: actionsKey) && !project.mcpServers.contains(where: MCPCatalog.isGitHubActionsServer)
        guard wantsHosted || wantsActions,
              let token = (try? workspace.vault.read(TaskSourceSync.gitHubTokenAccount)) ?? nil, !token.isEmpty else { return }
        var onGitHub = false
        for folder in folders {
            if let remotes = try? await host.run("git remote -v", in: folder, timeout: .seconds(15)), MCPCatalog.remotesAreOnGitHub(remotes.output) {
                onGitHub = true
                break
            }
        }
        guard onGitHub else { return }
        var updated = project
        var marks: [String] = []
        if wantsHosted, !updated.mcpServers.contains(where: MCPCatalog.isGitHubServer) {
            let name = updated.mcpServers.contains { $0.name == "github" } ? "github-hosted" : "github"
            var server = MCPCatalog.gitHubServer(tokenAccount: TaskSourceSync.gitHubTokenAccount)
            server.name = name
            updated.mcpServers.append(server)
            marks.append(key)
        }
        if wantsActions, !updated.mcpServers.contains(where: MCPCatalog.isGitHubActionsServer) {
            var server = MCPCatalog.gitHubActionsServer()
            if updated.mcpServers.contains(where: { $0.name == server.name }) { server.name = "github-actions" }
            updated.mcpServers.append(server)
            marks.append(actionsKey)
        }
        guard !marks.isEmpty else { return }
        if projects.update(updated) {
            for mark in marks { UserDefaults.standard.set(true, forKey: mark) }
        }
    }
    #endif

    /// The task board: its own side in Tasks | Code, the first tab otherwise.
    func showBoard() {
        taskID = nil
        if layout == .modes { mode = .agents }
        activeTab = .tasks
    }

    // MARK: Toolbar

    /// The project's bar, on the line of the window's buttons: the project and where it runs, then what to run and
    /// debug, then the panels.
    @ToolbarContentBuilder var projectToolbar: some ToolbarContent {
        // The project where every page has its title, its views in the middle (docs/DESIGN.md).
        ToolbarItem(placement: .navigation) {
            // The project's summary under its title, where the project is named, not in the files' panel.
            #if EDITOR_ONLY
            // The editor opens folders: the folder's name, and where it is on its menu.
            Text(verbatim: project.name)
                .font(.headline)
                .lineLimit(1)
                .padding(.leading, 4)
                .help(Text(verbatim: project.localFolders.map { ($0.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")))
                .contextMenu {
                    Button("Show in Finder", action: edit)
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(project.localFolders.first?.path(percentEncoded: false) ?? "", forType: .string)
                    }
                }
            #else
            Button { showsProjectInfo.toggle() } label: { ProjectTitle(project: project) }
                .buttonStyle(.plain)
                .padding(.leading, 4)
                .help("The project: where it runs, its repositories, agents and servers")
                .accessibilityLabel("Project Summary")
                .contextMenu { Button("Edit Project…", action: edit) }
                .popover(isPresented: $showsProjectInfo, arrowEdge: .bottom) { projectInfo }
            #endif
        }
        .sharedBackgroundVisibility(.hidden)
        // The repository and branch Git works on, beside the project, wherever the code shows.
        if hasGit, !mode.isResource, layout != .modes || mode == .editor {
            ToolbarItem(placement: .navigation) {
                GitBranchMenu(git: workspace.git, showLog: { showGit(.history) })
            }
            .sharedBackgroundVisibility(.hidden)
        }
        // With no tabs in the middle, what runs and the panels keep to the right.
        ToolbarSpacer(.flexible)
        // Running and debugging in an item of their own, there or not as a whole: inside the panels' item they left
        // it as wide as before when a database or cluster page hid them, the panels' buttons adrift in its middle
        // (the user, 2026-12-15: «опять уехало»). NSToolbar keeps an item's width; it adds and removes items cleanly.
        if showsRunning {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    // Where a Flutter app runs and debugs, beside Run and Debug as in VS Code's status bar.
                    // Running and debugging belong to the code: the Tasks side has none of it (docs/DESIGN.md).
                    if let flutterRoot {
                        FlutterDeviceMenu(targets: workspace.flutter, folder: flutterRoot.path(percentEncoded: false), host: files.host, localRoot: flutterRoot)
                    }
                    RunControls(runs: workspace.runs)
                    DebugControls(debugger: workspace.debugger, runs: workspace.runs)
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                ControlGroupBox(spacing: 0) {
                    // Tasks | Code has the board at its bottom; the other layouts here. Git, Databases and Kubernetes
                    // are at the bottom in every layout.
                    if layout != .modes {
                        Button(action: showBoard) {
                            Image(systemName: "rectangle.split.3x1")
                                .foregroundStyle(taskID == nil && activeTab == .tasks ? StudioColor.accent : .secondary)
                                .toolbarIcon("Kanban")
                        }
                        .help("Kanban (⇧⌘B)")
                        .accessibilityLabel("Kanban")
                    }
                    Button {
                        withAnimation(.snappy) { workspace.runs.showsPanel.toggle() }
                    } label: {
                        Image(systemName: "rectangle.bottomthird.inset.filled")
                            .foregroundStyle(workspace.runs.showsPanel ? StudioColor.accent : .secondary)
                            .toolbarIcon("Bottom panel")
                    }
                    .keyboardShortcut("j")
                    .help("Show or hide the bottom panel: runs, debugger and terminal (⌘J)")
                    .accessibilityLabel("Bottom panel")
                    if chosenTask != nil, layout == .ide {
                        Button {
                            withAnimation(.snappy) { showsChat.toggle() }
                        } label: {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .foregroundStyle(showsChat ? StudioColor.accent : .secondary)
                                .toolbarIcon("Task chat")
                        }
                        .keyboardShortcut("0", modifiers: [.command, .control])
                        .help("Show or hide the task’s chat (⌃⌘0)")
                        .accessibilityLabel("Task chat")
                    }
                    // The side panel's button is the last on the line, on every page (docs/DESIGN.md).
                    if showsPanelToggle {
                        Button {
                            withAnimation(.snappy) {
                                if !mode.isResource && shownTab == .git { showsGitFilesPanel.toggle() }
                                else { showsPanel.toggle() }
                            }
                        } label: {
                            Image(systemName: layout == .unified || filesOnRight ? "sidebar.right" : "sidebar.left")
                                .foregroundStyle((mode.isResource ? showsPanel : showsSidePanel) ? StudioColor.accent : .secondary)
                                .toolbarIcon(navigatorTitle)
                        }
                        .keyboardShortcut("0", modifiers: [.command, .option])
                        .help(mode.isResource ? Text(navigatorTitle) : Text("Show or hide the files panel (⌥⌘0)"))
                        .accessibilityLabel(Text(navigatorTitle))
                    } else if showsTaskPanelToggle {
                        #if !EDITOR_ONLY
                        PanelToggle(side: .trailing, shown: $showsTaskPanel, help: "Show or hide who took part and what the task spent (⌥⌘0)")
                        #endif
                    }
                }
            }
            // Shortcuts whose buttons the bar doesn't show: the board, the terminal and Git work in every layout.
            .background {
                Group {
                    #if !EDITOR_ONLY
                    Button("Kanban", action: showBoard).keyboardShortcut("b", modifiers: [.command, .shift])
                    #endif
                    Button("Terminal", action: toggleTerminal).keyboardShortcut("`", modifiers: .control)
                    if hasGit {
                        Button("Git", action: toggleGit).keyboardShortcut("9", modifiers: .command)
                    }
                    Button("Split Editor", action: toggleSplit).keyboardShortcut("\\", modifiers: .command)
                }
                .hidden()
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// The project's summary, in the popover under its title: where it runs and its repositories, its agents,
    /// servers, task sources and spend, and Edit Project….
    var projectInfo: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EnvironmentCard(project: project, projects: projects)
                    #if !EDITOR_ONLY
                    if project.environment.kind == .sandbox {
                        SandboxPanel(project: project, waiting: workspace.network.approvals.count) { showsNetwork = true }
                    }
                    ChipGroup(title: "Agents", items: project.team.isEmpty ? project.agentIDs.map { "@\($0)" } : project.team.map { "@\($0.handle)" + ($0.isCoordinator ? " ★" : "") }, empty: "No agents")
                    MCPStatusList(servers: project.mcpServers, mcp: workspace.mcp)
                    TaskSourcesStatus(workspace: workspace)
                    ProjectSpendCard(workspace: workspace)
                    #endif
                }
                .padding(12)
            }
            .frame(maxHeight: 520)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Spacer()
                Button("Edit Project…") {
                    showsProjectInfo = false
                    edit()
                }
            }
            .padding(10)
        }
        .frame(width: 360)
    }

    /// The project's uncommitted files, across its repositories.
    var changedFiles: Int { changeCounts.values.reduce(0, +) }

    /// The side panel: the files, and under them one line of Git — how many files are changed — that opens Git on
    /// them. The list itself, the commit, the diffs, the history are Git's one page (the user, 2026-12-14).
    var sidePanel: some View {
        VStack(spacing: 0) {
            filesPanel
            if hasGit {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                Button { showGit(.changes) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                        Text(changedFiles == 0 ? "No changes" : "Changed files: \(changedFiles)")
                            .foregroundStyle(changedFiles == 0 ? .secondary : .primary)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Git: the changes with their diffs and the commit, the history and the branches (⌘9)")
            }
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
    }

    @ViewBuilder var filesPanel: some View {
        if !fileRoots.isEmpty {
            FileTree(roots: fileRoots, host: files.host, isLocal: project.environment == .local, selection: $treeSelection,
                     focused: $focusedRoot,
                     summaries: workspace.git.summaries,
                     changes: changeCounts,
                     decorations: workspace.changes.decorations,
                     diffAction: diffAction,
                     showInGit: { root in
                         workspace.git.root = root
                         showGit(.history)
                     },
                     addFolder: folderAdding,
                     editProject: edit,
                     removeRoot: { removeRepository($0) })
            // Files change outside the editor too — agents, terminals, git — so the colours are read again
            // every 10 seconds while the tree shows and AI Studio is in front, and on coming back to it.
            .task {
                while !Task.isCancelled {
                    if NSApp.isActive { workspace.changes.refresh(quietly: true) }
                    try? await Task.sleep(for: .seconds(10))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                workspace.changes.refresh(quietly: true)
            }
        } else if loadingRoots {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: project.environment.symbol)
                    .font(.title)
                    .foregroundStyle(.tertiary)
                if let rootsError {
                    Text("The project’s files can’t be reached.")
                        .font(.callout.weight(.medium))
                    Text(verbatim: rootsError)
                        .font(.code(-2))
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(6)
                        .textSelection(.enabled)
                    HStack {
                        Button("Try Again") { Task { await loadRoots() } }
                    }
                    .controlSize(.small)
                } else {
                    note("The project has no repositories yet.")
                    HStack {
                        if project.environment == .local {
                            Button("Add Folder…", action: addFolder)
                        }
                        Button("Add Git Repository…", action: edit)
                    }
                    .controlSize(.small)
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
