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

/// A project's page, laid out like Orca: the task chosen in the sidebar and the files opened from the tree as
/// tabs in the middle, the project's files or setup on the right. One bar on top carries the tabs and the
/// project's actions; the files panel can be hidden, and the split is remembered.
struct ProjectView: View {
    let project: Project
    let projects: ProjectList
    let workspace: TaskWorkspace
    /// Posted with a task's id when it is clicked in the sidebar, chosen already or not.
    static let showTaskNotification = Notification.Name("StudioShowTask")
    @Binding var taskID: ProjectTask.ID?
    let edit: () -> Void
    let newTask: () -> Void
    @State var panel = Panel.files
    /// The repository the files show alone; nil for all. Run and Debug offer its configurations only.
    @State var focusedRoot: URL?

    /// The repository Run and Debug offer: the one shown alone, else the selected row's or the open file's.
    var runScope: String? {
        if let focusedRoot { return FileTree.key(focusedRoot) }
        var open: URL?
        if case .file(let url) = activeTab { open = url }
        let selected = (treeSelection ?? open).map(FileTree.key)
        guard let selected else { return nil }
        return fileRoots.map(FileTree.key).filter { selected == $0 || selected.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }
    @State var showsNetwork = false
    @State var files = OpenFiles()
    /// The repositories' folders on the project's host, as the file panel shows them.
    @State var fileRoots: [URL] = []
    /// Why the host's files can't be shown, such as an SSH host that doesn't answer.
    @State var rootsError: String?
    @State var loadingRoots = false
    /// Tabs waiting for the user to say what to do with their unsaved changes.
    @State var closing: [URL] = []
    @State var activeTab = Tab.tasks
    /// Agents (the task board and the chat with agents) or Editor (files, runs and the debugger); per project.
    @State var mode = Self.home
    @State var modeBeforeGit = Self.home
    /// In Tasks | Code, the task whose chat stays beside the code once the page leaves Tasks: the sidebar then
    /// chooses no task, so a click on it — the same one too — opens it on Tasks.
    @State var codeTask: ProjectTask.ID?

    enum Mode: String, CaseIterable {
        case agents, editor, git, databases, kubernetes
        /// Git, Databases, Kubernetes: shown in Code's place with their own panel, picked at the project's bottom.
        var isResource: Bool { [.git, .databases, .kubernetes].contains(self) }
        static func key(_ project: Project.ID) -> String { "ProjectMode.\(project.uuidString)" }
    }
    @State var treeSelection: URL?
    /// The project's Flutter app on this Mac, whose device the toolbar picks; nil without one.
    @State var flutterRoot: URL?
    @State var showsGoToFile = false
    @State var showsFindInFiles = false
    /// Find Usages, Go to Implementations, Go to Symbol: the list shown over the code.
    @State var navigationSheet: NavigationSheet?
    @State var findQuery = ""
    @State var findOptions = TextSearch.Options()
    /// The project's files as Go to File read them last.
    @State var fileIndex: [IndexedFile] = []
    @AppStorage("ShowsProjectPanel") var showsPanel = true
    /// The task's panel in Tasks | Code: who took part, what it spent.
    @AppStorage("ShowsTaskPanel") var showsTaskPanel = true
    /// The files panel on the code's right (the default) or its left; Settings → Editor → Layout.
    @AppStorage(EditorSettings.Key.filesOnRight) var filesOnRight = true
    /// The bottom panel's share of the page's height; the Git diff's by default, so both open alike.
    @AppStorage("RunPanelShare") var runPanelShare = RememberedVSplit<EmptyView, EmptyView>.bottomShare
    @AppStorage(ProjectLayout.key) var storedLayout = ProjectLayout.unified
    /// AI Studio Code has no tasks: its projects show Code and Git as tabs, as Tasks | Code | Git does.
    var layout: ProjectLayout {
        #if EDITOR_ONLY
        .modes
        #else
        // One Bar went (the user, 2026-12-11): the tasks aren't a tab among the files but the project's own page,
        // picked at its bottom beside Code, Git, Databases and Kubernetes — as Tasks | Code has them.
        storedLayout.shown
        #endif
    }
    /// Where a project opens: its tasks in AI Studio, its code in AI Studio Code.
    static var home: Mode {
        #if EDITOR_ONLY
        .editor
        #else
        .agents
        #endif
    }
    /// The task's chat beside the code in IDE, shown unless turned off.
    @AppStorage("ShowsProjectChat") var showsIDEChat = true
    /// …and on Code of Tasks | Code, where tasks have a side of their own: hidden until the chat button shows it.
    @AppStorage("ShowsTaskChatOnCode") var showsCodeChat = false
    var showsChat: Bool {
        get { layout == .ide ? showsIDEChat : showsCodeChat }
        nonmutating set { if layout == .ide { showsIDEChat = newValue } else { showsCodeChat = newValue } }
    }

    /// What the side panel holds: the files, or Git's branches while Git is shown.
    enum Panel: Hashable { case files, changes }
    /// The project's summary — where it runs, its repositories, agents, servers, spend — under its title.
    @State var showsProjectInfo = false

    enum Tab: Hashable {
        case tasks
        case file(URL)
        /// The diff of a changed file, one tab at a time.
        case diff
        /// Git's history: the log, branches, tags and stashes.
        case history

        var isFile: Bool { if case .file = self { true } else { false } }
    }
    /// Whether the History tab is open.
    @State var showsHistory = false
    /// The tab open before Git was shown, which leaving Git brings back.
    @State var tabBeforeGit: Tab?
    /// The file shown last: the code comes back to it from the tasks and from Git, not to the first tab.
    @State var lastFile: URL?

    var body: some View {
        watching(arranged)
    }

    /// The page itself, with its sheets.
    private var page: some View {
        VStack(spacing: 0) {
            if showsTabBar {
                TabBar(files: files, task: layout == .unified ? chosenTask : nil, showsTasks: showsTasksTab, diff: showsHistory ? nil : workspace.changes.shown, active: $activeTab, close: close) {
                    workspace.changes.closeDiff()
                    if activeTab == .diff { activeTab = .tasks }
                } closeHistory: {
                    closeHistory()
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(isPresented: $showsGoToFile) {
                    GoToFile(roots: fileRoots.map { $0.path(percentEncoded: false) }, host: files.host, index: $fileIndex,
                             open: openFound, close: { showsGoToFile = false })
                }
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(item: $navigationSheet) { sheet in
                    navigationView(sheet)
                }
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(isPresented: $showsFindInFiles) {
                    FindInFiles(roots: fileRoots.map { $0.path(percentEncoded: false) }, host: files.host, query: $findQuery, options: $findOptions,
                                open: openMatch, close: { showsFindInFiles = false })
                }
            #if !EDITOR_ONLY
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(isPresented: $showsNetwork) {
                    if let sandbox = project.networkSandbox {
                        SandboxNetworkSheet(sandbox: sandbox, watch: workspace.network) { showsNetwork = false }
                    }
                }
            SandboxApprovalBar(watch: workspace.network) { showsNetwork = true }
            #endif
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(isPresented: Binding(get: { workspace.git.showsCommit }, set: { workspace.git.showsCommit = $0 })) {
                    CommitSheet(git: workspace.git, done: { workspace.git.showsCommit = false }, push: { workspace.git.pushAfterCommit() })
                }
            Rectangle().fill(.clear).frame(height: 0)
                .sheet(isPresented: Binding(get: { workspace.git.showsPush }, set: { workspace.git.showsPush = $0 })) {
                    PushSheet(git: workspace.git) { workspace.git.showsPush = false }
                }
            Rectangle().fill(.clear).frame(height: 0)
                .confirmationDialog(closingTitle, isPresented: Binding(get: { !closing.isEmpty }, set: { if !$0 { closing = [] } })) {
                    Button(closing.count > 1 ? "Save All" : "Save") {
                        let saving = closing
                        closing = []
                        Task {
                            for url in saving {
                                if let buffer = files.buffer(url), await buffer.save() == false { continue }
                                forceClose(url)
                            }
                        }
                    }
                    Button("Don’t Save", role: .destructive) {
                        for url in closing { forceClose(url) }
                        closing = []
                    }
                    Button("Cancel", role: .cancel) { closing = [] }
                } message: {
                    Text("Your changes are lost if you don’t save them.")
                }
            layoutBody
            // Tasks is the project's page; the code, Git, databases and clusters are icons along its bottom.
            if dockItems.count > (layout == .modes ? 1 : 0) {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                ProjectDock(items: dockItems, chosen: mode.isResource || !showsHistory ? mode : Mode.git) { page in
                    if page == .git {
                        // Git stands in the code's place, the branches in the side panel; again, back to the tab before.
                        if showsHistory, !mode.isResource { closeHistory() } else { showHistory() }
                    } else {
                        // Leaving Git for a page goes to that page. Tasks and Code are switched between, never
                        // toggled: Code picked while shown stays Code. Databases or Kubernetes picked again goes back home.
                        if showsHistory {
                            closeHistory()
                            mode = page
                        } else {
                            mode = mode == page && page.isResource ? Self.home : page
                        }
                    }
                }
            }
        }
    }

    /// The page with its toolbar and what it does as the mode, the project or the task changes.
    private var arranged: some View {
        page
        .toolbar { projectToolbar }
        .onAppear {
            // The Agents/Editor switch went (2026-12-02): a project shows its tasks, files open beside them.
            mode = Self.home
            #if DEBUG
            // `-StudioMode editor` opens in that mode, for screenshots.
            if let forced = UserDefaults.standard.string(forKey: "StudioMode").flatMap(Mode.init) { mode = forced }
            // `-StudioGit YES` opens the Git page.
            if UserDefaults.standard.bool(forKey: "StudioGit") { showHistory() }
            // `-StudioNetwork YES` opens the sandbox's network window.
            if UserDefaults.standard.bool(forKey: "StudioNetwork") { showsNetwork = true }
            // `-StudioSheet projectSymbols` opens Go to Symbol in Project, empty, so no language server is asked.
            if DebugSheet.wants("projectSymbols") { navigationSheet = NavigationSheet(kind: .projectSymbols(near: nil)) }
            // `-StudioCycle <rounds>` goes through the project's modes and its repositories' logs that many times, a
            // second each, then writes "cycled" to the log: for watching memory across many switches.
            let rounds = UserDefaults.standard.integer(forKey: "StudioCycle")
            if rounds > 0 {
                Task {
                    for _ in 0..<rounds {
                        for next in [Mode.agents, .editor, .databases] {
                            mode = next
                            try? await Task.sleep(for: .seconds(1))
                        }
                        for root in workspace.git.roots {
                            workspace.git.root = root
                            try? await Task.sleep(for: .seconds(1))
                        }
                    }
                    NSLog("StudioCycle: cycled")
                }
            }
            #endif
        }
        .onChange(of: project.id) { mode = Self.home }
        .onChange(of: [hasGit, hasDatabases, hasKubernetes]) { leaveMissingPage() }
        .onChange(of: mode) { _, mode in
            // Git is no page of its own now: its history is a tab beside the code.
            if mode == .git {
                showHistory()
                return
            }
            UserDefaults.standard.set(mode.rawValue, forKey: Mode.key(project.id))
            // The Editor has no tasks tab: show an open file if there is one.
            if mode == .editor, activeTab == .tasks, let file = fileToShow { activeTab = .file(file) }
            // Tasks | Code keeps the Code side's tab for coming back; the other layouts show the tasks' tab.
            if mode == .agents, layout != .modes, activeTab != .tasks, !(activeTab.isFile) { activeTab = .tasks }
            // The hidden editor keeps no keyboard: typing on the Tasks side mustn't reach the file.
            if mode == .agents, layout == .modes { NSApp.keyWindow?.makeFirstResponder(nil) }
            if layout == .modes {
                if mode != .agents, let id = taskID {
                    codeTask = id
                    taskID = nil
                } else if mode == .agents {
                    if taskID == nil, let id = codeTask { taskID = id }
                    codeTask = nil
                }
            }
        }
        // A task picked in the sidebar is the Agents mode's.
        .onChange(of: taskID) { _, id in if id != nil { mode = .agents } }
        // …and so is one clicked there again while Code or Git is shown.
        .onReceive(NotificationCenter.default.publisher(for: Self.showTaskNotification)) { note in
            guard let id = note.object as? ProjectTask.ID, chosenTask(id) != nil else { return }
            taskID = id
            mode = .agents
            if layout != .ide { activeTab = .tasks }
        }
        .task(id: fileRoots) {
            flutterRoot = project.environment == .local ? await Self.flutterApp(in: fileRoots) : nil
        }
    }

    /// What the page keeps in step with the project: its language servers, debugger, runs and Git.
    private func watching(_ content: some View) -> some View {
        content
        #if DEBUG
        // The demo flags: `-StudioOpenFile <path in the project>` opens that file's tab, and the others below.
        .task(id: project.id) {
            try? await Task.sleep(for: .milliseconds(500))
            // The DEBUG flags below want the project's folders; a project of several repositories finds them later.
            for _ in 0..<40 where fileRoots.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            #if !EDITOR_ONLY
            if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.string(forKey: "StudioMode") == nil, !UserDefaults.standard.bool(forKey: "StudioGit") { taskID = workspace.tasks.first(where: { $0.assignee == "lead" })?.id }
            #if DEBUG
            // `-StudioOpenTask <title>` opens that task.
            // A project of many repositories reads its tasks later: looked for a while.
            if let title = UserDefaults.standard.string(forKey: "StudioOpenTask") {
                for _ in 0..<40 where workspace.tasks.first(where: { $0.title == title }) == nil { try? await Task.sleep(for: .milliseconds(250)) }
                taskID = workspace.tasks.first { $0.title == title }?.id
            }
            #endif
            #endif
            // `-StudioTerminal YES` opens the Terminal tab with a shell; `-StudioTerminals <n>` with n shells of the
            // offered kinds.
            if UserDefaults.standard.bool(forKey: "StudioTerminal") {
                try? await Task.sleep(for: .seconds(1))
                workspace.runs.showTerminal()
                let profiles = workspace.runs.terminalProfiles
                for index in 1..<max(1, UserDefaults.standard.integer(forKey: "StudioTerminals")) where !profiles.isEmpty {
                    let profile = profiles[index % profiles.count]
                    workspace.runs.terminals.open(name: profile.title, launch: profile.launch)
                }
                // `-StudioPanelMaximized YES`: the panel fills the page.
                if UserDefaults.standard.bool(forKey: "StudioPanelMaximized") { workspace.runs.isMaximized = true }
            }
            // `-StudioGoToFile <query>` opens Go to File with that query.
            if UserDefaults.standard.string(forKey: "StudioGoToFile") != nil, !fileRoots.isEmpty { showsGoToFile = true }
            // `-StudioFind <text>` opens Find in Files with that text.
            if let text = UserDefaults.standard.string(forKey: "StudioFind"), !fileRoots.isEmpty {
                findQuery = text
                showsFindInFiles = true
            }
            // `-StudioPanel changes` opens the side panel on Changes.
            if UserDefaults.standard.string(forKey: "StudioPanel") == "changes" { panel = .changes }
            if let path = UserDefaults.standard.string(forKey: "StudioOpenFile"), let root = fileRoots.first {
                treeSelection = root.appending(path: path)
                // `-StudioCursor <line>:<column>` puts the cursor there (1-based); `-StudioNavigate definition|usages|
                // implementations|symbols|project` then does what the Navigate menu does.
                if let spec = UserDefaults.standard.string(forKey: "StudioCursor") {
                    let url = root.appending(path: path)
                    let parts = spec.split(separator: ":").compactMap { Int($0) }
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        workspace.debugger.marks(for: url.path(percentEncoded: false)).reveal(line: parts.first ?? 1, character: (parts.count > 1 ? parts[1] : 1) - 1)
                        // `-StudioNavigateAfter <seconds>` waits for a server still indexing.
                        let wait = UserDefaults.standard.double(forKey: "StudioNavigateAfter")
                        try? await Task.sleep(for: .seconds(wait > 0 ? wait : 1))
                        // Steps after commas, 4 s apart: `definition,back`.
                        for step in (UserDefaults.standard.string(forKey: "StudioNavigate") ?? "").split(separator: ",") {
                            let navigation = codeNavigation
                            switch step {
                            case "definition": navigation?.definition?()
                            case "usages": navigation?.usages?()
                            case "implementations": navigation?.implementations?()
                            case "symbols": navigation?.fileSymbols?()
                            case "project": navigation?.workspaceSymbols?()
                            case "back": navigation?.back?()
                            case "forward": navigation?.forward?()
                            default: break
                            }
                            try? await Task.sleep(for: .seconds(4))
                        }
                    }
                }
                // `-StudioEntry run|debug:<line>` does what the gutter's menu at that line does, once the file is open.
                if let spec = UserDefaults.standard.string(forKey: "StudioEntry"), let colon = spec.firstIndex(of: ":"), let line = Int(spec[spec.index(after: colon)...]) {
                    let url = root.appending(path: path)
                    let kind = String(spec[..<colon])
                    Task {
                        try? await Task.sleep(for: .seconds(3))
                        let text = files.buffer(url)?.text ?? ""
                        guard let entry = EntryPoints.find(fileName: url.lastPathComponent, text: text).first(where: { $0.line == line }) else { return }
                        entryActions(url, entry).first { "\($0.kind)" == kind }?.perform()
                    }
                }
                // `-StudioDemoBreakpoints YES` marks lines 3–6 of that file with each kind of breakpoint.
                if UserDefaults.standard.bool(forKey: "StudioDemoBreakpoints") {
                    let file = root.appending(path: path).path(percentEncoded: false)
                    let debugger = workspace.debugger
                    debugger.setBreakpoint(file, line: 3, enabled: true)
                    debugger.edit(file, line: 4, condition: "total > 4")
                    debugger.edit(file, line: 5, logMessage: "total is {total}")
                    debugger.setBreakpoint(file, line: 8, enabled: true)
                    debugger.setEnabled(false, file, line: 8)
                }
            }
            // `-StudioPanel changes|project` picks the side panel; `-StudioDiff <path in the main repository>`
            // shows that file's diff.
            switch UserDefaults.standard.string(forKey: "StudioPanel") {
            case "changes": panel = .changes
            case "project": showsProjectInfo = true
            default: break
            }
            if let path = UserDefaults.standard.string(forKey: "StudioDiff") {
                try? await Task.sleep(for: .seconds(1.5))
                if let repository = workspace.changes.repositories.first, let file = repository.files.first(where: { $0.path == path }) {
                    workspace.changes.show(file, in: repository.root)
                }
            }
        }
        #endif
        .onChange(of: project.id) {
            files.closeAll()
            activeTab = .tasks
            treeSelection = nil
        }
        // In IDE the task's chat is beside the code; the tab stays.
        .onChange(of: taskID) { if layout != .ide { activeTab = .tasks } }
        // In Tasks | Code a file or a diff opened from anywhere shows on the Code side.
        .focusedSceneValue(\.goToFile, fileRoots.isEmpty ? nil : ProjectMenuAction { showsGoToFile = true })
        .focusedSceneValue(\.findInFiles, fileRoots.isEmpty ? nil : ProjectMenuAction { showsFindInFiles = true })
        .focusedSceneValue(\.codeNavigation, codeNavigation)
        .onChange(of: activeTab) { _, tab in
            // A file opened from the Git page or the Tasks side shows in the code.
            if mode == .git || mode == .databases || mode == .kubernetes, tab != .tasks { mode = layout == .modes ? .editor : modeBeforeGit }
            if layout == .modes, tab != .tasks, mode == .agents { mode = .editor }
        }
        // Git in the side panel brings Git's tab beside the code: the log and branches shouldn't have to be found
        // behind a button.
        // Run and Debug offer one repository's configurations: the one the files show alone, else the one whose
        // row or file is selected in the tree; nothing chosen, every repository's.
        .onChange(of: runScope, initial: true) { _, path in
            workspace.runs.repository = path
            workspace.debugger.repository = path
        }
        // Git isn't a file: it is shown while Git is chosen in the side panel, and choosing Files or Project brings
        // back the tab that was open before.
        .onChange(of: panel) { _, panel in
            if panel == .changes, hasGit, !showsHistory { showHistory() }
            if panel != .changes, showsHistory { closeHistory() }
        }
        .onChange(of: activeTab) { _, tab in
            if case .file(let url) = tab { lastFile = url }
        }
        // A file's or the tasks' tab picked while Git is shown leaves Git for the files.
        .onChange(of: activeTab) { (_, tab: Tab) in
            guard showsHistory, tab != Tab.history, tab != Tab.diff else { return }
            showsHistory = false
            if panel == .changes { panel = .files }
        }
        // A changed file's diff is a tab of its own, but under the log while Git is shown.
        .onChange(of: workspace.changes.shown?.file.path) { _, path in
            if path != nil, !showsHistory { activeTab = .diff }
        }
        .task(id: project.id) {
            #if !EDITOR_ONLY
            workspace.mcp.connectIfNeeded()
            #endif
            workspace.debugger.reveal = { path, _ in
                let url = URL(filePath: path)
                files.open(url)
                activeTab = .file(url)
            }
            let debugger = workspace.debugger
            workspace.languages.apply = { edits in
                do {
                    for (path, list) in edits {
                        let url = URL(filePath: path)
                        if let open = files.buffer(url) {
                            open.text = LSPTextEdit.apply(list, to: open.text)
                        } else {
                            let data = try await files.host.read(path)
                            try await files.host.write(Data(LSPTextEdit.apply(list, to: String(decoding: data, as: UTF8.self)).utf8), to: path)
                        }
                    }
                    return true
                } catch {
                    return false
                }
            }
            workspace.languages.reveal = { location in
                let url = URL(filePath: location.path)
                files.open(url)
                activeTab = .file(url)
                if layout == .modes, mode != .editor { mode = .editor }
                debugger.marks(for: location.path).reveal(line: location.line + 1, character: location.character)
            }
            workspace.languages.here = {
                guard case .file(let url) = activeTab else { return nil }
                let path = url.path(percentEncoded: false)
                let cursor = debugger.marks(for: path).cursor ?? (0, 0)
                return EditorLocation(path: path, line: cursor.line, character: cursor.character)
            }
        }
        .task(id: project) {
            #if !EDITOR_ONLY
            addSuggestedJira()
            #endif
            await loadRoots()
        }
        .onChange(of: activeTab) { _, tab in
            // The tree follows the file in front — a tab picked, Go to File, a definition — as VS Code's does.
            if case .file(let url) = tab, treeSelection != url { treeSelection = url }
        }
        .onChange(of: treeSelection) { _, url in
            // Folders open in the tree, not as tabs.
            guard let url, !url.hasDirectoryPath, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { return }
            files.open(url)
            activeTab = .file(url)
            // A file opened while Git, a database or a cluster is shown goes back to the code.
            if mode.isResource { mode = .editor }
        }
    }

    struct NavigationSheet: Identifiable {
        enum Kind {
            case usages(symbol: String, url: URL, text: String, at: (line: Int, character: Int))
            case implementations(symbol: String, url: URL, text: String, at: (line: Int, character: Int))
            case fileSymbols(URL, text: String)
            case projectSymbols(near: URL?)
        }
        let id = UUID()
        let kind: Kind
    }
}
