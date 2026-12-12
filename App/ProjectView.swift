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
    @State private var panel = Panel.files
    /// The repository the files show alone; nil for all. Run and Debug offer its configurations only.
    @State private var focusedRoot: URL?

    /// The repository Run and Debug offer: the one shown alone, else the selected row's or the open file's.
    private var runScope: String? {
        if let focusedRoot { return FileTree.key(focusedRoot) }
        var open: URL?
        if case .file(let url) = activeTab { open = url }
        let selected = (treeSelection ?? open).map(FileTree.key)
        guard let selected else { return nil }
        return fileRoots.map(FileTree.key).filter { selected == $0 || selected.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }
    @State private var showsNetwork = false
    @State private var files = OpenFiles()
    /// The repositories' folders on the project's host, as the file panel shows them.
    @State private var fileRoots: [URL] = []
    /// Why the host's files can't be shown, such as an SSH host that doesn't answer.
    @State private var rootsError: String?
    @State private var loadingRoots = false
    /// Tabs waiting for the user to say what to do with their unsaved changes.
    @State private var closing: [URL] = []
    @State private var activeTab = Tab.tasks
    /// Agents (the task board and the chat with agents) or Editor (files, runs and the debugger); per project.
    @State private var mode = Self.home
    @State private var modeBeforeGit = Self.home
    /// In Tasks | Code, the task whose chat stays beside the code once the page leaves Tasks: the sidebar then
    /// chooses no task, so a click on it — the same one too — opens it on Tasks.
    @State private var codeTask: ProjectTask.ID?

    enum Mode: String, CaseIterable {
        case agents, editor, git, databases, kubernetes
        /// Git, Databases, Kubernetes: shown in Code's place with their own panel, picked at the project's bottom.
        var isResource: Bool { [.git, .databases, .kubernetes].contains(self) }
        static func key(_ project: Project.ID) -> String { "ProjectMode.\(project.uuidString)" }
    }
    @State private var treeSelection: URL?
    /// The project's Flutter app on this Mac, whose device the toolbar picks; nil without one.
    @State private var flutterRoot: URL?
    @State private var showsGoToFile = false
    @State private var showsFindInFiles = false
    /// Find Usages, Go to Implementations, Go to Symbol: the list shown over the code.
    @State private var navigationSheet: NavigationSheet?
    @State private var findQuery = ""
    @State private var findOptions = TextSearch.Options()
    /// The project's files as Go to File read them last.
    @State private var fileIndex: [IndexedFile] = []
    @AppStorage("ShowsProjectPanel") private var showsPanel = true
    /// The task's panel in Tasks | Code: who took part, what it spent.
    @AppStorage("ShowsTaskPanel") private var showsTaskPanel = true
    /// The files panel on the code's right (the default) or its left; Settings → Editor → Layout.
    @AppStorage(EditorSettings.Key.filesOnRight) private var filesOnRight = true
    /// The bottom panel's share of the page's height; the Git diff's by default, so both open alike.
    @AppStorage("RunPanelShare") private var runPanelShare = RememberedVSplit<EmptyView, EmptyView>.bottomShare
    @AppStorage(ProjectLayout.key) private var storedLayout = ProjectLayout.unified
    /// AI Studio Code has no tasks: its projects show Code and Git as tabs, as Tasks | Code | Git does.
    private var layout: ProjectLayout {
        #if EDITOR_ONLY
        .modes
        #else
        // One Bar went (the user, 2026-12-11): the tasks aren't a tab among the files but the project's own page,
        // picked at its bottom beside Code, Git, Databases and Kubernetes — as Tasks | Code has them.
        storedLayout.shown
        #endif
    }
    /// Where a project opens: its tasks in AI Studio, its code in AI Studio Code.
    private static var home: Mode {
        #if EDITOR_ONLY
        .editor
        #else
        .agents
        #endif
    }
    /// The task's chat beside the code in IDE, shown unless turned off.
    @AppStorage("ShowsProjectChat") private var showsIDEChat = true
    /// …and on Code of Tasks | Code, where tasks have a side of their own: hidden until the chat button shows it.
    @AppStorage("ShowsTaskChatOnCode") private var showsCodeChat = false
    private var showsChat: Bool {
        get { layout == .ide ? showsIDEChat : showsCodeChat }
        nonmutating set { if layout == .ide { showsIDEChat = newValue } else { showsCodeChat = newValue } }
    }

    /// What the side panel holds: the files, or Git's branches while Git is shown.
    private enum Panel: Hashable { case files, changes }
    /// The project's summary — where it runs, its repositories, agents, servers, spend — under its title.
    @State private var showsProjectInfo = false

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
    @State private var showsHistory = false
    /// The tab open before Git was shown, which leaving Git brings back.
    @State private var tabBeforeGit: Tab?
    /// The file shown last: the code comes back to it from the tasks and from Git, not to the first tab.
    @State private var lastFile: URL?

    var body: some View {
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
                ProjectDock(items: dockItems, chosen: mode.isResource || !showsHistory ? mode : .git) { page in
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
        .toolbar { projectToolbar }
        #if DEBUG
        // `-StudioOpenFile <path in the project>` opens that file's tab, for screenshots.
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
        .onChange(of: activeTab) { _, tab in
            guard showsHistory, tab != .history, tab != .diff else { return }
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

    @ViewBuilder
    private func navigationView(_ sheet: NavigationSheet) -> some View {
        let languages = workspace.languages
        let roots = fileRoots.map { $0.path(percentEncoded: false) }
        let close = { navigationSheet = nil }
        switch sheet.kind {
        case .usages(let symbol, let url, let text, let at):
            CodeUsagesSheet(title: symbol.isEmpty ? String(localized: "Usages") : String(localized: "Usages of \(symbol)"), roots: roots,
                            load: { try await languages.usages(url, text: text, at: at) }, open: languages.go, close: close)
        case .implementations(let symbol, let url, let text, let at):
            CodeUsagesSheet(title: symbol.isEmpty ? String(localized: "Implementations") : String(localized: "Implementations of \(symbol)"), roots: roots,
                            load: { try await languages.implementations(url, text: text, at: at) }, opensSingle: true, open: languages.go, close: close)
        case .fileSymbols(let url, let text):
            SymbolsSheet(title: "Go to Symbol in File", roots: roots, all: { await languages.symbols(url, text: text) }, search: nil,
                         open: languages.go, close: close)
        case .projectSymbols(let url):
            SymbolsSheet(title: "Go to Symbol in Project", roots: roots, all: nil, search: { await languages.workspaceSymbols($0, near: url) },
                         open: languages.go, close: close)
        }
    }

    /// The Navigate menu for the file in front; Back and Forward wherever there is somewhere to go.
    private var codeNavigation: CodeNavigation? {
        let languages = workspace.languages
        var navigation = CodeNavigation()
        if !languages.backStack.isEmpty { navigation.back = { languages.goBack() } }
        if !languages.forwardStack.isEmpty { navigation.forward = { languages.goForward() } }
        guard case .file(let url) = activeTab, let buffer = files.buffer(url) else {
            return navigation.back == nil && navigation.forward == nil ? nil : navigation
        }
        let path = url.path(percentEncoded: false)
        let marks = workspace.debugger.marks(for: path)
        navigation.goToLine = {
            guard let answer = TextPrompt.ask(String(localized: "Go to Line"), detail: String(localized: "A line, or line:column."), value: "") else { return }
            let parts = answer.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let line = parts.first, line > 0 else { return }
            languages.go(to: EditorLocation(path: path, line: line - 1, character: max((parts.count > 1 ? parts[1] : 1) - 1, 0)))
        }
        guard languages.main(for: path) != nil else { return navigation }
        let cursor = { marks.cursor ?? (0, 0) }
        navigation.definition = {
            Task {
                if let first = await languages.definitions(url, text: buffer.text, at: cursor()).first { languages.go(to: first) }
            }
        }
        navigation.usages = {
            let at = cursor()
            navigationSheet = NavigationSheet(kind: .usages(symbol: Self.word(in: buffer.text, at: at), url: url, text: buffer.text, at: at))
        }
        navigation.implementations = {
            let at = cursor()
            navigationSheet = NavigationSheet(kind: .implementations(symbol: Self.word(in: buffer.text, at: at), url: url, text: buffer.text, at: at))
        }
        navigation.fileSymbols = { navigationSheet = NavigationSheet(kind: .fileSymbols(url, text: buffer.text)) }
        navigation.workspaceSymbols = { navigationSheet = NavigationSheet(kind: .projectSymbols(near: url)) }
        return navigation
    }

    /// The identifier at a 0-based line and UTF-16 column, for the list's title.
    static func word(in text: String, at position: (line: Int, character: Int)) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.indices.contains(position.line) else { return "" }
        let utf16 = Array(String(lines[position.line]).utf16)
        func isWord(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return scalar == "_" || scalar == "$" || CharacterSet.alphanumerics.contains(scalar)
        }
        var start = min(max(position.character, 0), utf16.count)
        var end = start
        while start > 0, isWord(utf16[start - 1]) { start -= 1 }
        while end < utf16.count, isWord(utf16[end]) { end += 1 }
        return String(decoding: utf16[start..<end], as: UTF16.self)
    }

    /// Opens a file Go to File found, in the code.
    private func openFound(_ file: IndexedFile) {
        let url = URL(filePath: file.root).appending(path: file.path)
        files.open(url)
        activeTab = .file(url)
        if layout == .modes, mode != .editor { mode = .editor }
    }

    /// Opens the file of a line Find in Files found, at that line.
    private func openMatch(_ match: TextMatch) {
        openFound(match.file)
        let path = URL(filePath: match.root).appending(path: match.path).path(percentEncoded: false)
        workspace.debugger.marks(for: path).reveal(line: match.line)
    }

    /// Closes a tab, asking first when its file has unsaved changes.
    private func close(_ url: URL) {
        close([url])
    }

    /// Closes tabs; those with unsaved changes wait for one question about all of them.
    private func close(_ urls: [URL]) {
        let dirty = urls.filter(files.isDirty)
        for url in urls where !dirty.contains(url) { forceClose(url) }
        closing = dirty
    }

    private var closingTitle: Text {
        closing.count == 1
            ? Text("Save changes to \(closing[0].lastPathComponent)?")
            : Text("Save changes to \(closing.count) files?")
    }

    /// The Databases page, or back to where the project was.
    private func toggleDatabases() { toggle(.databases) }

    /// The Kubernetes page, or back to where the project was.
    private func toggleKubernetes() { toggle(.kubernetes) }

    /// A page of its own — Git, Databases, Kubernetes — or back to where the project was before any of them.
    private func toggle(_ page: Mode) {
        if mode == page {
            mode = modeBeforeGit
        } else {
            if ![.git, .databases, .kubernetes].contains(mode) { modeBeforeGit = mode }
            mode = page
        }
    }

    /// ⌘9: Git — its log in the code's place, the branches and changes in the side panel; again, back to the tab before.
    private func toggleGit() {
        if activeTab == .history, mode == .editor || layout != .modes {
            closeHistory()
        } else {
            showHistory()
        }
    }

    /// Opens the History tab, on the code's side, with the side panel on Git.
    private func showHistory() {
        if layout == .modes || mode.isResource { mode = layout == .modes ? .editor : modeBeforeGit }
        if mode.isResource { mode = Self.home }
        if !showsHistory, activeTab != .history, activeTab != .diff { tabBeforeGit = activeTab }
        showsHistory = true
        activeTab = .history
        panel = .changes
        showsPanel = true
    }

    /// The file the code shows when it comes back: the one shown last while it is open, else the first.
    private var fileToShow: URL? {
        if let lastFile, files.urls.contains(lastFile) { return lastFile }
        return files.urls.first
    }

    private func closeHistory() {
        showsHistory = false
        // The diff picked under the log goes with it.
        if tabBeforeGit != .diff { workspace.changes.closeDiff() }
        guard activeTab == .history || activeTab == .diff else { return }
        if case .file(let url)? = tabBeforeGit, files.urls.contains(url) {
            activeTab = .file(url)
        } else if tabBeforeGit == .tasks, showsTasksTab {
            activeTab = .tasks
        } else {
            activeTab = fileToShow.map { .file($0) } ?? .tasks
        }
        if panel == .changes { panel = .files }
    }

    private func forceClose(_ url: URL) {
        guard let index = files.urls.firstIndex(of: url) else { return }
        files.close(url)
        workspace.languages.closed(url)
        if activeTab == .file(url) {
            activeTab = files.urls.isEmpty ? .tasks : .file(files.urls[min(index, files.urls.count - 1)])
        }
        if treeSelection == url { treeSelection = nil }
    }


    /// The center with the run panel under it when it is shown.
    private var centerWithRuns: some View {
        withRuns { middle }
    }

    /// A page with the run panel (runs, debugger, terminal) under it when it is shown: tasks and code, and Git,
    /// Databases and Kubernetes too, so ⌘J works on every page.
    private func withRuns<Page: View>(@ViewBuilder _ page: () -> Page) -> some View {
        let maximized = workspace.runs.showsPanel && workspace.runs.isMaximized
        let page = page()
        return GeometryReader { geometry in
            let total = geometry.size.height
            let height = min(max(runPanelShare * total, 90), max(total - 120, 90))
            VStack(spacing: 0) {
                // Kept while the panel fills the page, so the open task and files keep their state.
                page
                    .frame(maxHeight: maximized ? 0 : .infinity)
                    .opacity(maximized ? 0 : 1)
                    .allowsHitTesting(!maximized)
                if workspace.runs.showsPanel {
                    if !maximized {
                        BottomPanelHandle(height: Binding(get: { height }, set: { runPanelShare = total > 0 ? $0 / total : runPanelShare }))
                    }
                    RunPanel(runs: workspace.runs, debugger: workspace.debugger)
                        .frame(maxHeight: maximized ? .infinity : height)
                        .frame(height: maximized ? nil : height)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            // However the panel opens or closes — ⌘J, a run, the debugger, its last session ending — it slides, as
            // its own close button always made it.
            .animation(.snappy, value: workspace.runs.showsPanel)
            .animation(.snappy, value: maximized)
        }
    }

    /// The chosen task, or the way to one; and the open file over it.
    private var center: some View {
        ZStack {
            Group {
                if layout == .modes, mode == .editor {
                    EditorHome(hasFiles: !files.urls.isEmpty)
                } else {
                    tasksPage
                }
            }
            .opacity(shownTab == .tasks ? 1 : 0)
            .allowsHitTesting(shownTab == .tasks)
            // The open tab's page stays while the Tasks side is shown, hidden: coming back finds the file where it
            // was — scrolled, folded, selected — and the log or the diff as they were.
            if case .file(let url) = activeTab {
                FileViewer(
                    url: url, root: fileRoots.first { url.path.hasPrefix($0.path) } ?? url.deletingLastPathComponent(), files: files, marks: marks(for: url),
                    editorTarget: EditorTarget(path: url.path(percentEncoded: false), line: workspace.debugger.marks(for: url.path(percentEncoded: false)).executionLine, environment: project.environment),
                    entryActions: { entryActions(url, $0) }, flutter: workspace.flutter, languages: workspace.languages,
                    openFile: { file in
                        files.open(file)
                        activeTab = .file(file)
                    }
                )
                .opacity(shownTab == activeTab ? 1 : 0)
                .allowsHitTesting(shownTab == activeTab)
                .disabled(shownTab != activeTab)
            }
            if activeTab == .history {
                GitPanel(git: workspace.git, changes: workspace.changes, localDiff: { workspace.changes.shown.map { AnyView(diffPage($0)) } }, askAgents: newTaskFromGit)
                    .opacity(shownTab == activeTab ? 1 : 0)
                    .allowsHitTesting(shownTab == activeTab)
                    .disabled(shownTab != activeTab)
            }
            if activeTab == .diff, let shown = workspace.changes.shown {
                diffPage(shown)
                .opacity(shownTab == activeTab ? 1 : 0)
                .allowsHitTesting(shownTab == activeTab)
                .disabled(shownTab != activeTab)
            }
        }
    }

    /// A changed file's diff: on its own tab, or under the Git log's uncommitted changes.
    private func diffPage(_ shown: ProjectChanges.Shown) -> some View {
        DiffView(shown: shown, editorTarget: shown.file.kind == .deleted ? nil : EditorTarget(
            path: (shown.root as NSString).appendingPathComponent(shown.file.path),
            line: shown.diff?.lines.first { $0.kind == .added }?.newNumber, environment: project.environment
        ), open: shown.file.kind == .deleted ? nil : {
            let url = URL(filePath: (shown.root as NSString).appendingPathComponent(shown.file.path))
            files.open(url)
            activeTab = .file(url)
        }, changes: workspace.changes, sendBack: sendBack(for: shown))
    }

    /// The chosen task, or the board; AI Studio Code shows its code instead.
    @ViewBuilder private var tasksPage: some View {
        #if EDITOR_ONLY
        EditorHome(hasFiles: !files.urls.isEmpty)
        #else
        if layout != .ide, let id = taskID, let task = workspace.task(id) {
            TaskDetail(task: task, workspace: workspace, open: { taskID = $0 }, showsPanel: showsTaskPanelToggle && showsTaskPanel)
                .id(task.id)
        } else if workspace.tasks.isEmpty {
            NoTaskChosen(hasTasks: false, workspace: workspace, addSource: addSource, create: newTask)
        } else {
            TaskBoard(workspace: workspace, addSource: addSource, open: { taskID = $0 }, newTask: newTask)
        }
        #endif
    }

    /// A note about a changed file for the chosen task's agent, sent as the next message in the task.
    private func sendBack(for shown: ProjectChanges.Shown) -> ((String) -> Void)? {
        #if EDITOR_ONLY
        return nil
        #else
        guard let id = taskID, let task = workspace.task(id), !workspace.session(for: task).isRunning else { return nil }
        return { note in
            let path = shown.fullPath
            workspace.ask(String(localized: "About \(path): \(note.trimmingCharacters(in: .whitespacesAndNewlines))"), about: task)
            activeTab = .tasks
        }
        #endif
    }

    /// The editor's marks for a file, with Run, Debug, Release and Profile for the entry points it shows.
    private func marks(for url: URL) -> DebugMarks {
        let path = url.path(percentEncoded: false)
        let marks = workspace.debugger.marks(for: path)
        marks.entryMenu = { line in
            let text = files.buffer(url)?.text ?? ""
            guard let entry = EntryPoints.find(fileName: url.lastPathComponent, text: text).first(where: { $0.line == line }) else { return nil }
            let menu = NSMenu()
            for action in entryActions(url, entry) {
                menu.addItem(ActionMenuItem(action.title, symbol: action.symbol, handler: action.perform))
            }
            return menu.items.isEmpty ? nil : menu
        }
        return marks
    }

    /// What can be done with an entry point of a file: run it, debug it, run a release build, profile it.
    private func entryActions(_ url: URL, _ entry: EntryPoint) -> [EntryAction] {
        let runs = workspace.runs
        let debugger = workspace.debugger
        let file = url.lastPathComponent
        let folder = url.deletingLastPathComponent().path(percentEncoded: false)
        var actions: [EntryAction] = []
        // A Flutter app goes to the device chosen over the file; debugging needs one named when several are there.
        let device = url.pathExtension == "dart" ? workspace.flutter.chosen : nil
        func onDevice(_ run: RunConfiguration) -> RunConfiguration {
            device.map { run.setting([FlutterDevices.deviceVariable: $0]) } ?? run
        }
        if let run = entry.runConfiguration(folder: folder, file: file).map(onDevice) {
            actions.append(EntryAction(kind: .run, title: String(localized: "Run ‘\(entry.title)’"), symbol: "play.fill") { runs.run(run) })
        }
        if var debug = DebugConfiguration.entry(entry, folder: folder, file: file) {
            if url.pathExtension == "dart", entry.kind == .main {
                debug = debug.on(flutterDevice: device ?? (project.environment.kind == .local ? DebugConfiguration.defaultFlutterDevice(packageRoot: debug.workspace) : nil))
            }
            actions.append(EntryAction(kind: .debug, title: String(localized: "Debug ‘\(entry.title)’"), symbol: "ladybug.fill") {
                runs.panelTab = .debug
                runs.showsPanel = true
                debugger.debug(debug)
            })
        }
        if let release = entry.releaseConfiguration(folder: folder, file: file).map(onDevice) {
            actions.append(EntryAction(kind: .release, title: String(localized: "Run Release ‘\(entry.title)’"), symbol: "bolt.fill") { runs.run(release) })
        }
        if let profile = entry.profileConfiguration(folder: folder, file: file).map(onDevice) {
            actions.append(EntryAction(kind: .profile, title: String(localized: "Profile ‘\(entry.title)’"), symbol: "speedometer") { runs.run(profile) })
        }
        return actions
    }

    /// Finds the repositories' folders on the project's host — `~` as the host's home — and checks that the
    /// host answers, so the panel can say why when it doesn't.
    private func loadRoots() async {
        let host = ProjectHosts.host(for: project)
        files.host = host
        let debugger = workspace.debugger
        let languages = workspace.languages
        languages.host = host
        let changes = workspace.changes
        files.saved = {
            debugger.saved($0)
            languages.saved($0)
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
        loadingRoots = true
        defer { loadingRoots = false }
        do {
            if folders.contains(where: { $0.hasPrefix("~") }) {
                let home = try await host.run("printf %s \"$HOME\"", in: "/", timeout: .seconds(30)).output
                folders = folders.map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
            }
            _ = try await host.list(folders[0])
            // A clone made before its repository's ignored `.vscode/` was brought along.
            if host is SandboxHost || host is ContainerHost {
                await WorkspaceSettings.bring(folders, to: host)
                // Go's private modules as this Mac downloaded them, in the background: the first build there needs them.
                let repositories = folders
                Task.detached {
                    await GoPrivateModules.bring(to: host)
                    await PubGitPackages.bring(repositories, to: host)
                }
            }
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
            #endif
            await workspace.runs.reload(host: host, folders: folders)
            await workspace.debugger.reload(host: host, folders: folders, runs: workspace.runs.configurations)
            workspace.runs.afterSave = { [weak debugger = workspace.debugger, weak runs = workspace.runs] in
                guard let debugger, let runs else { return }
                await debugger.reload(host: host, folders: folders, runs: runs.configurations)
            }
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
            fileRoots = []
            rootsError = error.localizedDescription
        }
    }

    // MARK: Layouts

    /// What the middle shows: the open tab, but only tasks on the Tasks side of Tasks | Code.
    private var shownTab: Tab {
        layout == .modes && mode == .agents ? .tasks : activeTab
    }

    /// The tab bar shows in every layout but the Tasks side of Tasks | Code.
    private var showsTabBar: Bool {
        !mode.isResource && (layout != .modes || mode == .editor) && (showsTasksTab || !files.urls.isEmpty || workspace.changes.shown != nil)
    }

    /// The first tab: the task or the board in One Bar, the board in IDE; Tasks | Code keeps tasks to its Tasks side.
    private var showsTasksTab: Bool {
        layout != .modes
    }

    /// The project: its tasks, or its code with the side panel; Git, a database or a cluster, picked at the
    /// project's bottom, stands in the code's place with its own panel (docs/DESIGN.md).
    private var layoutBody: some View { projectLayout }

    /// What the middle shows: Git, Databases or Kubernetes when one is picked, otherwise the tasks or the code.
    @ViewBuilder private var middle: some View {
        switch mode {
        #if !EDITOR_ONLY
        case .databases:
            DatabasesPage(model: workspace.databases, mcp: workspace.mcp, addServer: addServer, removeServer: removeServer(named:))
        case .kubernetes:
            KubernetesPage(model: workspace.kubernetes, mcp: workspace.mcp, editProject: edit, contextsChanged: allowKubeContexts)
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
    private var newTaskFromGit: ((String, String) -> Void)? {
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

    @ViewBuilder private var projectLayout: some View {
        switch layout {
        case .unified:
            if showsSidePanel {
                RememberedSplit(storageKey: "ProjectPanelFraction", minLeading: 420, minTrailing: 240, panel: .trailing) {
                    centerWithRuns
                } trailing: {
                    sidePanel
                }
            } else {
                centerWithRuns
            }
        case .modes where mode == .agents:
            centerWithRuns
        case .modes, .ide:
            if showsSidePanel, filesOnRight {
                RememberedSplit(storageKey: "ProjectTreeFractionRight", minLeading: 560, minTrailing: 200, defaultFraction: 0.22, panel: .trailing) {
                    codeWithChat
                } trailing: {
                    sidePanel
                }
            } else if showsSidePanel {
                RememberedSplit(storageKey: "ProjectTreeFraction", minLeading: 200, minTrailing: 560, defaultFraction: 0.8, panel: .leading) {
                    sidePanel
                } trailing: {
                    codeWithChat
                }
            } else {
                codeWithChat
            }
        }
    }

    /// The editor with the runs under it, and the chosen task's chat beside it.
    @ViewBuilder private var codeWithChat: some View {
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

    private var chosenTask: ProjectTask? { (taskID ?? (mode == .editor ? codeTask : nil)).flatMap(chosenTask) }

    private func chosenTask(_ id: ProjectTask.ID) -> ProjectTask? {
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
    private func addSuggestedJira() {
        if let jira = TaskSourceSync.suggestedJira(from: project.mcpServers, besides: project.taskSources) { addSource(jira) }
    }

    /// A cluster made or deleted on the Kubernetes page: when the project's first Kubernetes server lists the
    /// contexts it may use, the new one joins them and the deleted one leaves. With no list it sees them all already.
    private func allowKubeContexts(added: [String], removed: [String]) {
        var edited = project
        guard let index = edited.mcpServers.firstIndex(where: { server in
            guard case .stdio(let command, _, let env) = server.transport else { return false }
            return command.hasSuffix("k8s-mcp") || env.keys.contains { $0.hasPrefix("KUBE_") }
        }), case .stdio(let command, let args, var env) = edited.mcpServers[index].transport else { return }
        let allowed = (env["KUBE_CONTEXTS_ALLOWED"] ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        // None listed allows every context but production ones: new ones join by themselves, and taking one out
        // lists the rest — `added` then carries them.
        guard !allowed.isEmpty || !removed.isEmpty else { return }
        let next = allowed.filter { !removed.contains($0) } + added.filter { !allowed.contains($0) && !removed.contains($0) }
        guard next != allowed else { return }
        env["KUBE_CONTEXTS_ALLOWED"] = next.joined(separator: ", ")
        edited.mcpServers[index].transport = .stdio(command: command, args: args, env: env)
        _ = projects.update(edited)
    }

    /// A server added on a resource page, as Edit Project → MCP servers adds it; the workspace connects it at once.
    private func addServer(_ server: MCPServerConfig) {
        var edited = project
        edited.mcpServers.append(server)
        _ = projects.update(edited)
    }

    /// A server taken out of the project on a resource page; what it reaches is left alone.
    private func removeServer(named name: String) {
        var edited = project
        edited.mcpServers.removeAll { $0.name == name }
        _ = projects.update(edited)
    }

    private func addSource(_ kind: TaskSourceConfig.Kind) {
        var edited = project
        edited.taskSources.append(TaskSourceConfig(kind: kind))
        _ = projects.update(edited)
    }
    #endif

    /// Adding a folder from the Files panel, where the project's files are on this Mac.
    private var folderAdding: (() -> Void)? {
        project.environment == .local ? { addFolder() } : nil
    }

    /// A folder added from the Files panel, as the project's settings add it: a folder of several repositories
    /// adds each of them.
    private func addFolder() {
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
    private func removeRepository(_ root: URL) {
        var edited = project
        edited.repositories.removeAll { FileTree.key(URL(filePath: $0.path, directoryHint: .isDirectory)) == FileTree.key(root) }
        guard edited.repositories != project.repositories else { return }
        _ = projects.update(edited)
    }

    /// The first Flutter app in the folders, three levels down at most (`apps/frontend`): a pubspec.yaml that
    /// depends on the Flutter SDK, beside a lib/main.dart.
    nonisolated private static func flutterApp(in roots: [URL]) async -> URL? {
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
    private var changeCounts: [String: Int] {
        Dictionary(workspace.changes.repositories.map { ($0.root, $0.files.count) }, uniquingKeysWith: { first, _ in first })
    }

    #if !EDITOR_ONLY
    /// The chosen task's chat beside the code. Tasks are made and chosen in one place — Tasks — so without a
    /// task chosen the column isn't there.
    private var chatColumn: some View {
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
    private func toggleTerminal() {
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
    private var hasGit: Bool { !workspace.git.summaries.isEmpty }
    #if EDITOR_ONLY
    private var hasDatabases: Bool { false }
    private var hasKubernetes: Bool { false }
    #else
    private var hasDatabases: Bool { workspace.mcp.reachesDatabases() }
    private var hasKubernetes: Bool { !workspace.mcp.kubeTargets().isEmpty }
    #endif

    /// The icons along the project's bottom: its tasks and its code, then Git where its folders are repositories,
    /// Databases where its MCP servers reach a database, storage or a broker, Kubernetes where one reaches a cluster.
    private var dockItems: [ProjectDock.Item] {
        var items: [ProjectDock.Item] = []
        // The other layouts show the tasks and the code together: only what stands in their place.
        if layout == .modes {
            #if !EDITOR_ONLY
            items.append(.init(mode: .agents, symbol: "checklist", title: "Tasks", detail: "The board and the tasks’ chats (⇧⌘B)"))
            #endif
            items.append(.init(mode: .editor, symbol: "chevron.left.forwardslash.chevron.right", title: "Code", detail: "Files, the editor, running and debugging"))
        }
        if hasGit { items.append(.init(mode: .git, symbol: "arrow.triangle.branch", title: "Git", detail: "The log, the branches and the uncommitted changes (⌘9)")) }
        if hasDatabases { items.append(.init(mode: .databases, symbol: "cylinder.split.1x2", title: "Databases", detail: "As the project’s MCP servers reach them")) }
        if hasKubernetes { items.append(.init(mode: .kubernetes, symbol: "helm", title: "Kubernetes", detail: "The project’s clusters")) }
        return items
    }

    /// Git, Databases and Kubernetes have their own panel where the side panel stands; it comes back with the code.
    private var showsSidePanel: Bool { showsPanel && !mode.isResource }

    /// Running and debugging belong to the code; Git, a database or a cluster has its own panel, which ⌥⌘0 shows.
    private var showsRunning: Bool { layout != .modes || mode == .editor }
    private var showsPanelToggle: Bool { layout != .modes || mode != .agents }
    /// On Tasks with a task open, ⌥⌘0 is the task's panel — not while the board shows, the task gone.
    private var showsTaskPanelToggle: Bool {
        #if EDITOR_ONLY
        false
        #else
        !showsPanelToggle && taskID.flatMap(workspace.task) != nil
        #endif
    }

    /// A page the project no longer has (its server removed) goes back to where the project was.
    private func leaveMissingPage() {
        if showsHistory, !hasGit { closeHistory() }
        let missing = mode == .git || (mode == .databases && !hasDatabases) || (mode == .kubernetes && !hasKubernetes)
        if missing { mode = [.git, .databases, .kubernetes].contains(modeBeforeGit) ? Self.home : modeBeforeGit }
    }

    #if !EDITOR_ONLY
    /// GitHub's MCP server for a project whose repository is on GitHub, with AI Studio's GitHub token: added
    /// once, so a server the user removes stays removed.
    private func addGitHubServer(folders: [String], host: any ProjectHost) async {
        let key = "GitHubServerAdded.\(project.id.uuidString)"
        guard !UserDefaults.standard.bool(forKey: key), !project.mcpServers.contains(where: MCPCatalog.isGitHubServer),
              let token = (try? workspace.vault.read(TaskSourceSync.gitHubTokenAccount)) ?? nil, !token.isEmpty else { return }
        var onGitHub = false
        for folder in folders {
            if let remotes = try? await host.run("git remote -v", in: folder, timeout: .seconds(15)), MCPCatalog.remotesAreOnGitHub(remotes.output) {
                onGitHub = true
                break
            }
        }
        guard onGitHub, !project.mcpServers.contains(where: MCPCatalog.isGitHubServer) else { return }
        var updated = project
        let name = updated.mcpServers.contains { $0.name == "github" } ? "github-hosted" : "github"
        var server = MCPCatalog.gitHubServer(tokenAccount: TaskSourceSync.gitHubTokenAccount)
        server.name = name
        updated.mcpServers.append(server)
        if projects.update(updated) { UserDefaults.standard.set(true, forKey: key) }
    }
    #endif

    /// The task board: its own side in Tasks | Code, the first tab otherwise.
    private func showBoard() {
        taskID = nil
        if layout == .modes { mode = .agents }
        activeTab = .tasks
    }

    // MARK: Toolbar

    /// The project's bar, on the line of the window's buttons: the project and where it runs, then what to run and
    /// debug, then the panels.
    @ToolbarContentBuilder private var projectToolbar: some ToolbarContent {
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
        // With no tabs in the middle, what runs and the panels keep to the right.
        ToolbarSpacer(.flexible)
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                // Where a Flutter app runs and debugs, beside Run and Debug as in VS Code's status bar.
                // Running and debugging belong to the code: the Tasks side has none of it (docs/DESIGN.md).
                if showsRunning, let flutterRoot {
                    FlutterDeviceMenu(targets: workspace.flutter, folder: flutterRoot.path(percentEncoded: false), host: files.host, localRoot: flutterRoot)
                }
                if showsRunning {
                    RunControls(runs: workspace.runs)
                    DebugControls(debugger: workspace.debugger, runs: workspace.runs)
                }
                ControlGroupBox {
                    // Tasks | Code has the board at its bottom; the other layouts here. Git, Databases and Kubernetes
                    // are at the bottom in every layout.
                    if layout != .modes {
                        Button(action: showBoard) {
                            Image(systemName: "rectangle.split.3x1")
                                .foregroundStyle(taskID == nil && activeTab == .tasks ? StudioColor.accent : .secondary)
                        }
                        .help("Task board (⇧⌘B)")
                        .accessibilityLabel("Task board")
                    }
                    Button {
                        withAnimation(.snappy) { workspace.runs.showsPanel.toggle() }
                    } label: {
                        Image(systemName: "rectangle.bottomthird.inset.filled")
                            .foregroundStyle(workspace.runs.showsPanel ? StudioColor.accent : .secondary)
                    }
                    .keyboardShortcut("j")
                    .help("Show or hide the bottom panel: runs, debugger and terminal (⌘J)")
                    .accessibilityLabel("Bottom panel")
                    if chosenTask != nil, layout == .ide || (layout == .modes && mode == .editor) {
                        Button {
                            withAnimation(.snappy) { showsChat.toggle() }
                        } label: {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .foregroundStyle(showsChat ? StudioColor.accent : .secondary)
                        }
                        .keyboardShortcut("0", modifiers: [.command, .control])
                        .help("Show or hide the task’s chat (⌃⌘0)")
                        .accessibilityLabel("Task chat")
                    }
                    // The side panel's button is the last on the line, on every page (docs/DESIGN.md).
                    if showsPanelToggle {
                        Button {
                            withAnimation(.snappy) { showsPanel.toggle() }
                        } label: {
                            Image(systemName: layout == .unified || filesOnRight ? "sidebar.right" : "sidebar.left")
                                .foregroundStyle(showsPanel ? StudioColor.accent : .secondary)
                        }
                        .keyboardShortcut("0", modifiers: [.command, .option])
                        .help("Show or hide the files panel (⌥⌘0)")
                        .accessibilityLabel("Files panel")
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
                    Button("Task board", action: showBoard).keyboardShortcut("b", modifiers: [.command, .shift])
                    #endif
                    Button("Terminal", action: toggleTerminal).keyboardShortcut("`", modifiers: .control)
                    if hasGit {
                        Button("Git", action: toggleGit).keyboardShortcut("9", modifiers: .command)
                    }
                }
                .hidden()
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// The project's summary, in the popover under its title: where it runs and its repositories, its agents,
    /// servers, task sources and spend, and Edit Project….
    private var projectInfo: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EnvironmentCard(project: project, projects: projects)
                    #if !EDITOR_ONLY
                    if project.environment.kind == .sandbox {
                        SandboxPanel(project: project, waiting: workspace.network.approvals.count) { showsNetwork = true }
                    }
                    if project.environment.kind == .container {
                        ContainerPanel(project: project)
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

    private var sidePanel: some View {
        VStack(spacing: 0) {
            // Files, or Git's branches while Git — picked at the project's bottom — is shown; no switch over them.
            switch panel {
            case .files:
                if !fileRoots.isEmpty {
                    FileTree(roots: fileRoots, host: files.host, isLocal: project.environment == .local, selection: $treeSelection,
                             focused: $focusedRoot,
                             summaries: workspace.git.summaries,
                             changes: changeCounts,
                             decorations: workspace.changes.decorations,
                             showInGit: { root in
                                 workspace.git.root = root
                                 showHistory()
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
                            Button("Try Again") { Task { await loadRoots() } }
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
            case .changes:
                GitSideView(git: workspace.git, changeCounts: changeCounts, showHistory: showHistory)
                    .onAppear { workspace.changes.refresh() }
            }
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
    }
}

/// The chat and the open files, as tabs; ⌘W closes the open file.
private struct TabBar: View {
    let files: OpenFiles
    /// The task the first tab shows, if one is chosen.
    let task: ProjectTask?
    /// The tasks tab is the Agents mode's; the Editor mode shows files only.
    var showsTasks = true
    let diff: ProjectChanges.Shown?
    @Binding var active: ProjectView.Tab
    let close: ([URL]) -> Void
    let closeDiff: () -> Void
    var closeHistory: () -> Void = {}

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                if showsTasks {
                    tab(.tasks, title: task.map { Text(verbatim: $0.title) } ?? Text("Tasks"), symbol: "checklist", closable: nil)
                }
                ForEach(files.urls, id: \.self) { url in
                    tab(.file(url), title: Text(verbatim: url.lastPathComponent), symbol: "", file: url.lastPathComponent, closable: url)
                }
                if let diff {
                    diffTab(diff)
                }
            }
        }
        .frame(height: 36)
        .background {
            if case .file(let url) = active {
                Button("Close Tab") { close([url]) }
                    .keyboardShortcut("w")
                    .hidden()
            }
        }
    }

    /// The diff's tab, in italics as a preview.
    private func diffTab(_ diff: ProjectChanges.Shown) -> some View {
        let isActive = active == .diff
        return HStack(spacing: 6) {
            Image(systemName: "plusminus")
                .font(.caption)
                .foregroundStyle(isActive ? StudioColor.accent : .secondary)
            Text(verbatim: (diff.file.path as NSString).lastPathComponent)
                .font(.callout.italic())
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
            Button(action: closeDiff) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12, height: 12)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close the diff")
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if isActive { Rectangle().fill(StudioColor.accent).frame(height: 2) }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(StudioColor.hairline).frame(width: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { active = .diff }
        .help(Text(verbatim: diff.file.path))
    }

    /// A tab; a file's tab shows the file's own icon, others `symbol`.
    private func tab(_ tab: ProjectView.Tab, title: Text, symbol: String, file: String? = nil, closable: URL?) -> some View {
        let isActive = active == tab
        return HStack(spacing: 6) {
            if let file {
                FileIcon(fileName: file, size: 14)
            } else {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(isActive ? StudioColor.accent : .secondary)
            }
            title
                .font(.callout)
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            if let closable {
                Button {
                    close([closable])
                } label: {
                    // A dot while the file has unsaved changes, as editors mark them.
                    Image(systemName: files.isDirty(closable) ? "circle.fill" : "xmark")
                        .font(.system(size: files.isDirty(closable) ? 7 : 9, weight: .semibold))
                        .foregroundStyle(files.isDirty(closable) ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close \(closable.lastPathComponent)")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if isActive {
                Rectangle().fill(StudioColor.accent).frame(height: 2)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(StudioColor.hairline).frame(width: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { active = tab }
        .contextMenu {
            if let closable {
                let urls = files.urls
                let index = urls.firstIndex(of: closable) ?? 0
                Button("Close") { close([closable]) }
                Button("Close Others") { close(urls.filter { $0 != closable }) }
                    .disabled(urls.count < 2)
                Button("Close Tabs to the Right") { close(Array(urls.dropFirst(index + 1))) }
                    .disabled(index == urls.count - 1)
                Divider()
                Button("Close All") { close(urls) }
                Divider()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([closable]) }
            } else if !files.urls.isEmpty {
                Button("Close All Files") { close(files.urls) }
            }
        }
    }
}

/// The line over a bottom panel, dragged to change the panel's height.
struct BottomPanelHandle: View {
    @Binding var height: Double
    @State private var dragStart: Double?

    var body: some View {
        Rectangle()
            .fill(StudioColor.hairline)
            .frame(height: 1)
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = dragStart ?? height
                            dragStart = start
                            height = max(start - drag.translation.height, 90)
                        }
                        .onEnded { _ in dragStart = nil })
            }
    }
}

#if DEBUG
/// Appends a line to `-StudioSoakReport <file>`, if given.
@MainActor func soakReport(_ line: String) {
    guard let path = UserDefaults.standard.string(forKey: "StudioSoakReport") else { return }
    let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    try? (text + line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}
#endif

/// Two panes side by side — or, `vertical`, one above the other, the trailing one below as the terminal is — with a
/// draggable divider; the trailing pane's share of the width (height) is remembered.
struct RememberedSplit<Leading: View, Trailing: View>: View {
    /// A side panel (docs/DESIGN.md): its width in points, 320 until dragged, kept between 260 and 480 whatever
    /// the window's width, rather than a share of the window.
    enum Panel { case leading, trailing }
    static var panelWidths: ClosedRange<Double> { 260...480 }

    let minLeading: CGFloat
    let minTrailing: CGFloat
    @AppStorage private var fraction: Double
    @AppStorage private var panelWidth: Double
    private let panel: Panel?
    @State private var dragStart: Double?
    private let leading: Leading
    private let trailing: Trailing
    /// A pane folded away: it slides out at its width, as the window's sidebar does, and the other keeps its views.
    private let hidesLeading: Bool
    private let hidesTrailing: Bool
    private let vertical: Bool

    /// `defaultFraction`: the trailing pane's share until the user drags the divider.
    /// `panel`: which side is a side panel, whose width is kept in points.
    init(storageKey: String, minLeading: CGFloat, minTrailing: CGFloat, defaultFraction: Double = 0.5, panel: Panel? = nil, hidesLeading: Bool = false,
         hidesTrailing: Bool = false, vertical: Bool = false, @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        _fraction = AppStorage(wrappedValue: defaultFraction, storageKey)
        _panelWidth = AppStorage(wrappedValue: 320, storageKey + "Width")
        self.panel = panel
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.hidesLeading = hidesLeading
        self.hidesTrailing = hidesTrailing
        self.vertical = vertical
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        GeometryReader { geometry in
            let length = vertical ? geometry.size.height : geometry.size.width
            let open = clamped(share(length), length: length) * length
            let trailingLength = hidesTrailing ? 0 : hidesLeading ? length : open
            let leadingFull = max(length - open - 1, 0)
            let leadingLength = hidesLeading ? 0 : hidesTrailing ? length : leadingFull
            if vertical {
                VStack(spacing: 0) {
                    leading
                        .frame(height: hidesTrailing ? length : leadingFull)
                        .frame(height: leadingLength, alignment: .bottom)
                        .clipped()
                    divider(length: length)
                    trailing
                        .frame(height: hidesLeading ? length : open)
                        .frame(height: trailingLength, alignment: .top)
                        .clipped()
                }
            } else {
                HStack(spacing: 0) {
                    leading
                        .frame(width: hidesTrailing ? length : leadingFull)
                        .frame(width: leadingLength, alignment: .trailing)
                        .clipped()
                    divider(length: length)
                    trailing
                        .frame(width: hidesLeading ? length : open)
                        .frame(width: trailingLength, alignment: .leading)
                        .clipped()
                }
            }
        }
    }

    private func divider(length: CGFloat) -> some View {
        let folded = hidesLeading || hidesTrailing
        return Rectangle()
            .fill(StudioColor.hairline)
            .frame(width: vertical ? nil : 1, height: vertical ? 1 : nil)
            .overlay {
                Color.clear
                    .frame(width: vertical ? nil : 9, height: vertical ? 9 : nil)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = dragStart ?? clamped(share(length), length: length)
                            dragStart = start
                            let moved = vertical ? drag.translation.height : drag.translation.width
                            keep(clamped(start - moved / length, length: length), length: length)
                        }
                        .onEnded { _ in dragStart = nil })
            }
            .frame(width: vertical ? nil : (folded ? 0 : 1), height: vertical ? (folded ? 0 : 1) : nil)
            .opacity(folded ? 0 : 1)
    }

    /// The trailing side's share of `length`: as kept, or from the side panel's width.
    private func share(_ length: CGFloat) -> Double {
        guard let panel, length > 0 else { return fraction }
        let width = min(max(panelWidth, Self.panelWidths.lowerBound), Self.panelWidths.upperBound)
        return panel == .trailing ? width / length : (length - width - 1) / length
    }

    private func keep(_ share: Double, length: CGFloat) {
        guard let panel else { fraction = share; return }
        let trailing = share * length
        let width = panel == .trailing ? trailing : length - trailing - 1
        panelWidth = min(max(width, Self.panelWidths.lowerBound), Self.panelWidths.upperBound)
    }

    private func clamped(_ value: Double, length: CGFloat) -> Double {
        guard length > minLeading + minTrailing else { return 0.5 }
        return min(max(value, minTrailing / length), 1 - minLeading / length)
    }
}

/// Where the project's code comes from, and where its files live and its commands run.
private struct EnvironmentCard: View {
    let project: Project
    let projects: ProjectList
    @State private var showsAll = false
    static let fewRepositories = 6

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: project.environment.symbol)
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 6) {
                Text(project.environment.kindTitle)
                    .font(.body.weight(.semibold))
                // The summary repeats the kind on this Mac; elsewhere it names the host or the kit.
                if project.environment.kind != .local {
                    Text(verbatim: project.environment.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                // One line a repository, its path on hover: fifteen with their paths filled the panel. Past a few,
                // the rest behind "All N".
                let shown = showsAll || project.repositories.count <= Self.fewRepositories
                    ? project.repositories : Array(project.repositories.prefix(Self.fewRepositories - 1))
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(shown) { repository in
                        let place = repository.path.isEmpty ? repository.source.summary : (repository.path as NSString).abbreviatingWithTildeInPath
                        Label(repository.name, systemImage: repository.source.symbol)
                            .font(.callout)
                            .lineLimit(1)
                            .help(Text(verbatim: place))
                            .contextMenu {
                                Button("Copy Path") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(repository.path.isEmpty ? place : repository.path, forType: .string)
                                }
                            }
                    }
                    if project.repositories.count > Self.fewRepositories {
                        Button { withAnimation(.snappy) { showsAll.toggle() } } label: { showsAll ? Text("Fewer") : Text("All \(project.repositories.count)") }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            Spacer()
            if !project.localFolders.isEmpty {
                Button { projects.revealInFinder(project) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                    .accessibilityLabel("Show in Finder")
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct ChipGroup: View {
    let title: LocalizedStringKey
    let items: [String]
    let empty: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            if items.isEmpty {
                Text(empty)
                    .foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        Text(verbatim: item)
                            .font(.callout)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ProjectEnvironment {
    /// Where the project runs, in one line.
    var summary: String {
        switch self {
        case .local: String(localized: "This Mac")
        case .ssh(let host, let login): "ssh · \(login?.user.map { "\($0)@" } ?? "")\(host)"
        case .sandbox(let kit): "sbx · \(kit.isEmpty ? "shell" : kit)"
        case .container(let image): "container · \(image.isEmpty ? "ai-studio" : image)"
        }
    }

    var kindTitle: LocalizedStringKey {
        switch self {
        case .local: "This Mac"
        case .ssh: "SSH"
        case .sandbox: "Docker Sandbox"
        case .container: "Apple Container"
        }
    }

    var symbol: String {
        switch self {
        case .local: "laptopcomputer"
        case .ssh: "server.rack"
        case .sandbox: "checkerboard.shield"
        case .container: "shippingbox"
        }
    }
}

extension ProjectSource {
    var symbol: String {
        switch self {
        case .folder: "folder"
        case .repository: "arrow.triangle.branch"
        }
    }

    var summary: String {
        switch self {
        case .folder(let path): String(localized: "From the folder \((path as NSString).abbreviatingWithTildeInPath)")
        case .repository(let url): String(localized: "From \(url)")
        }
    }
}

#if !EDITOR_ONLY
/// The project's MCP servers and how each is doing: connecting, its tool count, or why it failed.
private struct MCPStatusList: View {
    let servers: [MCPServerConfig]
    let mcp: ProjectMCP

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MCP servers")
                    .font(.headline)
                Spacer()
                if !servers.isEmpty {
                    Button("Reconnect") { mcp.reconnect() }
                        .controlSize(.small)
                }
            }
            if servers.isEmpty {
                Text("None. Add servers in Edit Project…")
                    .foregroundStyle(.secondary)
            }
            ForEach(servers) { server in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        statusMark(mcp.statuses[server.name])
                        Text(verbatim: server.name)
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text(statusText(mcp.statuses[server.name], complete: server.isComplete))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if case .failed(let reason)? = mcp.statuses[server.name] {
                        Text(verbatim: reason)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    @ViewBuilder private func statusMark(_ status: MCPHub.Status?) -> some View {
        switch status {
        case .connecting?: ProgressView().controlSize(.mini)
        case .connected?: Circle().fill(StudioColor.success).frame(width: 8, height: 8)
        case .failed?: Circle().fill(StudioColor.failure).frame(width: 8, height: 8)
        case nil: Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 8, height: 8)
        }
    }

    private func statusText(_ status: MCPHub.Status?, complete: Bool) -> LocalizedStringKey {
        switch status {
        case .connecting?: "Connecting…"
        case .connected(let tools)?: "Tools: \(tools)"
        case .failed?: "Didn’t start"
        case nil: complete ? "Not started" : "Incomplete"
        }
    }
}
#endif

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runHandler), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func runHandler() { handler() }
}

/// Views left to right, on as many lines as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map { row in row.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(row.count - 1, 0)) }.max() ?? 0
        let height = rows.map { $0.map(\.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        var index = 0
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.minX
            let height = row.map(\.height).max() ?? 0
            for size in row {
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
                index += 1
            }
            y += height + spacing
        }
    }

    private func rows(for subviews: Subviews, width: CGFloat) -> [[CGSize]] {
        var rows: [[CGSize]] = [[]]
        var lineWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].isEmpty, lineWidth + spacing + size.width > width {
                rows.append([])
                lineWidth = 0
            }
            lineWidth += (rows[rows.count - 1].isEmpty ? 0 : spacing) + size.width
            rows[rows.count - 1].append(size)
        }
        return rows
    }
}

/// One thing to do with an entry point, for its gutter menu and the bar over its file.
struct EntryAction {
    enum Kind { case run, debug, release, profile }
    let kind: Kind
    let title: String
    let symbol: String
    let perform: () -> Void
}

/// The Editor mode before a file is open: where files come from.
private struct EditorHome: View {
    let hasFiles: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(hasFiles ? "Pick a file’s tab above" : "Open a file from the tree")
                .font(.title3.weight(.semibold))
            hint
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hint: Text {
        #if EDITOR_ONLY
        Text("Run, debug and profile from the bar over a file; history and branches are in Git, the terminal under ⌃`.")
        #else
        Text("Run, debug and profile from the bar over a file; tasks and their agents are in Tasks, history and branches in Git.")
        #endif
    }
}

/// The project's name and where it runs, as a coloured badge: this Mac, an SSH host or a sandbox.
/// The project's pages as tabs in the title bar: each as wide as its name, the chosen one in a soft pill — not a
/// segmented control, whose segments all take the widest name's width.
/// The project's views as icons along its bottom, at the right, as an IDE's tool window buttons: the shown one lit; Git,
/// Databases or Kubernetes picked again goes back to the tasks.
private struct ProjectDock: View {
    struct Item {
        let mode: ProjectView.Mode
        let symbol: String
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
    }

    let items: [Item]
    let chosen: ProjectView.Mode
    let pick: (ProjectView.Mode) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            ForEach(items, id: \.mode) { item in
                DockButton(item: item, isChosen: item.mode == chosen) { pick(item.mode) }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .animation(.snappy(duration: 0.22), value: chosen)
    }
}

/// One view at the project's bottom, in the app's colours: grey, the shown one tinted in a pill with its name.
private struct DockButton: View {
    let item: ProjectDock.Item
    let isChosen: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: item.symbol)
                    .font(.callout.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                if isChosen {
                    Text(item.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .padding(.horizontal, isChosen ? 10 : 7)
            .frame(minWidth: 28)
            .frame(height: 24)
            .background {
                if isChosen {
                    Capsule().fill(.quaternary)
                } else if hovered {
                    Capsule().fill(Color.primary.opacity(0.07))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(Text("\(Text(item.title)): \(Text(item.detail))"))
        .accessibilityLabel(Text(item.title))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// Tabs in the middle of the window's line: a project's Tasks | Code, Setup's sections.
struct ModeTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let tabs: [(Value, LocalizedStringKey)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs.indices, id: \.self) { index in
                let (value, title) = tabs[index]
                let chosen = value == selection
                Button { selection = value } label: {
                    Text(title)
                        .font(.system(size: 13, weight: chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background {
                            if chosen { Capsule().fill(Color.primary.opacity(0.10)) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().strokeBorder(StudioColor.hairline))
        .fixedSize()
    }
}

private struct ProjectTitle: View {
    let project: Project

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: project.name)
                .font(.headline)
                .lineLimit(1)
            // Not a Label: a toolbar shows a label's icon alone.
            HStack(spacing: 4) {
                Image(systemName: project.environment.symbol)
                Text(verbatim: project.environment.summary).lineLimit(1)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
        }
        .fixedSize()
        .help(Text("\(project.environment.summary) — \(project.repositories.map(\.name).joined(separator: ", ")). Click to edit the project."))
    }

    private var tint: Color {
        switch project.environment.kind {
        case .local: .secondary
        case .ssh: .orange
        case .sandbox, .container: StudioColor.accent
        }
    }
}

/// Two panes one over the other with a draggable divider; the bottom pane's share of the height is remembered.
/// Without a bottom pane the top one fills the height.
struct RememberedVSplit<Top: View, Bottom: View>: View {
    /// The bottom's share until the user drags: the Git diff's and the bottom panel's, so they open alike.
    static var bottomShare: Double { 0.38 }

    let minTop: CGFloat
    let minBottom: CGFloat
    @AppStorage private var fraction: Double
    @State private var dragStart: Double?
    private let top: Top
    private let bottom: Bottom?

    init(storageKey: String, minTop: CGFloat, minBottom: CGFloat, defaultFraction: Double = bottomShare,
         @ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom?) {
        _fraction = AppStorage(wrappedValue: defaultFraction, storageKey)
        self.minTop = minTop
        self.minBottom = minBottom
        self.top = top()
        self.bottom = bottom()
    }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let open = clamped(fraction, height: height) * height
            VStack(spacing: 0) {
                top.frame(height: bottom == nil ? height : max(height - open - 1, 0))
                if let bottom {
                    Rectangle()
                        .fill(StudioColor.hairline)
                        .frame(height: 1)
                        .overlay {
                            Color.clear
                                .frame(height: 9)
                                .contentShape(Rectangle())
                                .onHover { inside in
                                    if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                                }
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { drag in
                                        let start = dragStart ?? clamped(fraction, height: height)
                                        dragStart = start
                                        fraction = clamped(start - drag.translation.height / height, height: height)
                                    }
                                    .onEnded { _ in dragStart = nil })
                        }
                    bottom.frame(height: open)
                }
            }
        }
    }

    private func clamped(_ value: Double, height: CGFloat) -> Double {
        guard height > minTop + minBottom else { return 0.5 }
        return min(max(value, minBottom / height), 1 - minTop / height)
    }
}
