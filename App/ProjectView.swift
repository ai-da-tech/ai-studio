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
    @State private var languageWindowID = UUID()
    let project: Project
    let projects: ProjectList
    let workspace: TaskWorkspace
    /// Posted with a task's id when it is clicked in the sidebar, chosen already or not.
    static let openTaskWorkspace = Notification.Name("StudioOpenTaskWorkspace")
    static let showTaskNotification = Notification.Name("StudioShowTask")
    /// The project's row in the sidebar was clicked: its page shows the task board, whatever it showed before (the
    /// user, 2026-12-14: "clicking a project on the left should always open the board with the tasks").
    static let showBoardNotification = Notification.Name("StudioShowBoard")
    @Binding var taskID: ProjectTask.ID?
    let edit: () -> Void
    let newTask: () -> Void
    /// The page a window opened for it starts on: Tasks or Code; nil for the project's usual one.
    var startMode: Mode?
    /// Opens Tasks or Code in a window of its own, for another desktop; nil where there are no such windows.
    var openInWindow: ((Mode) -> Void)?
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
    /// The project's open files, shared by its windows.
    var files: OpenFiles { OpenFiles.of(project.id) }
    /// The repositories' folders on the project's host, as the file panel shows them.
    @State var fileRoots: [URL] = []
    /// Why the host's files can't be shown, such as an SSH host that doesn't answer.
    @State var rootsError: String?
    @State var loadingRoots = false
    /// Tabs waiting for the user to say what to do with their unsaved changes.
    @State var closing: [URL] = []
    @State var activeTab = Tab.tasks
    @AppStorage(CodeGitLayout.key) var codeLayout = CodeGitLayout.studio
    @State var gitDockOpen = false
    @State var readingMode: EditorAction?
    @State var assistantInput: EditorInput?
    @State var editorTests: TestDraft?
    var isolatedEditor: Bool { readingMode != nil && codeVisible && focusedCodeURL != nil }
    @State var changesNavigator = false
    @AppStorage("StudioCodeChat") var studioChat = false
    /// The code's other half, when it is split right or down.
    @State var split = EditorSplit()
    /// Agents (the task board and the chat with agents) or Editor (files, runs and the debugger); per project.
    @State var mode = Self.home
    @State var modeBeforeGit = Self.home
    /// In Tasks | Code, the task whose chat stays beside the code once the page leaves Tasks: the sidebar then
    /// chooses no task, so a click on it — the same one too — opens it on Tasks.
    @State var codeTask: ProjectTask.ID?

    enum Mode: String, CaseIterable {
        case agents, editor, git, databases, kubernetes, team
        /// Git, Databases, Kubernetes, Team: shown in Code's place with their own panel, picked at the project's bottom.
        var isResource: Bool { [.git, .databases, .kubernetes, .team].contains(self) }
        static func key(_ project: Project.ID) -> String { "ProjectMode.\(project.uuidString)" }
    }
    @State var treeSelection: URL?
    @State var trashTarget: URL?
    @State var trashed: LocalTrashTarget?
    /// The project's Flutter app on this Mac, whose device the toolbar picks; nil without one.
    @State var flutterRoot: URL?
    /// A preview next to the editor, independent of the selected debug session.
    @State var showsMobileDevices = false
    @State private var devicePanelID = UUID()
    @State private var deviceLogs = false
    @State private var iosPreview = DevicePreviewSettings()
    @State private var androidPreview = DevicePreviewSettings()
    @State var deviceWindow = MobileDeviceWindow()
    @State var mobileAndroid = false
    @State var showsGoToFile = false
    @State var showsFindInFiles = false
    /// Find Usages, Go to Implementations, Go to Symbol: the list shown over the code.
    @State var navigationSheet: NavigationSheet?
    @State var findQuery = ""
    @State var findOptions = TextSearch.Options()
    /// The project's files as Go to File read them last.
    @State var fileIndex: [IndexedFile] = []
    @AppStorage("ShowsProjectPanel") var showsPanel = true
    @AppStorage("ShowsGitFilesPanel") var showsGitFilesPanel = false
    /// The task's panel in Tasks | Code: who took part, what it spent.
    @AppStorage("ShowsTaskPanel") var showsTaskPanel = true
    /// The files panel on the code's right (the default) or its left; Settings → Projects → Layout.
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
    /// Studio can opt into the selected task chat without changing the task layout.
    var showsChat: Bool {
        get { layout == .ide ? showsIDEChat : studioChat && mode == .editor }
        nonmutating set { if layout == .ide { showsIDEChat = newValue } else { studioChat = newValue } }
    }

    /// The project's summary — where it runs, its repositories, agents, servers, spend — under its title.
    @State var showsProjectInfo = false

    enum Tab: Hashable {
        case tasks
        case file(URL)
        /// Git: the changes with their diffs, the history, the branches — one tab.
        case git

        var isFile: Bool { if case .file = self { true } else { false } }
    }
    /// The file shown last: the code comes back to it from the tasks and from Git, not to the first tab.
    @State var lastFile: URL?

    var body: some View {
        watching(arranged)
            .modifier(EditorTrashDialog(target: $trashTarget, enabled: project.environment == .local) { target in
                for file in files.urls.filter(target.includes) { forceClose(file) }
                files.closed.removeAll(where: target.includes)
                if let focusedRoot, target.includes(focusedRoot) { self.focusedRoot = nil }
                trashed = target
            })
    }

    /// The page itself, with its sheets.
    private var page: some View {
        VStack(spacing: 0) {
            if codeVisible && codeLayout == .studio && !isolatedEditor {
                studioBar
                Divider()
            }
            // Split, the tab bar is the main half's own, over it.
            if showsTabBar, !showsSplit, !isolatedEditor {
                tabBar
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
                                guard let buffer = files.buffer(url), await buffer.save(),
                                      files.buffer(url) === buffer, !buffer.isDirty else { continue }
                                forceClose(url)
                            }
                        }
                    }
                    Button("Don’t Save", role: .destructive) {
                        for url in closing { forceClose(url) }
                        closing = []
                    }
                    .disabled(closing.contains { files.buffer($0)?.savingFile == true })
                    Button("Cancel", role: .cancel) { closing = [] }
                } message: {
                    Text("Your changes are lost if you don’t save them.")
                }
                .onChange(of: closing) { old, new in
                    for url in old where !new.contains(url) { files.buffer(url)?.confirmingClose = false }
                }
            if isolatedEditor, let url = focusedCodeURL {
                fileViewer(url, inSplit: split.isFocused, openFile: show)
                    .environment(\.editorReadingMode, readingMode)
                    .frame(maxWidth: readingMode == .focusCode ? 900 : .infinity)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topTrailing) {
                        Button { readingMode = nil } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                            .buttonStyle(.borderless).help("Exit Focus Mode").padding(8)
                    }
            } else { followingGit(codeWorkspace) }
            // Tasks is the project's page; the code, Git, databases and clusters are icons along its bottom.
            if !isolatedEditor && dockItems.count > (layout == .modes ? 1 : 0) {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // The code workspace owns Git in each of the three layouts.
                ProjectDock(items: dockItems, chosen: mode, openInWindow: openInWindow) { page in
                    // Tasks and Code are switched between, never toggled: Code picked while shown stays Code.
                    // Databases or Kubernetes picked again goes back home.
                    mode = mode == page && page.isResource ? Self.home : page
                }
            }
        }
    }

    func openDeviceWindow() {
        guard !deviceWindow.focus() else { return }
        if !showsMobileDevices, let platform = workspace.flutter.chosenDevice?.platform {
            mobileAndroid = platform.hasPrefix("android")
        }
        if showsMobileDevices { (mobileAndroid ? androidPreview : iosPreview).prepareMove() }
        showsMobileDevices = false
        deviceWindow.show(title: project.name, panel: devicePanel(detached: true)) {
            // Refresh the retained inspector even when the window was closed directly.
            devicePanelID = UUID()
        }
    }

    private func devicePanel(detached: Bool) -> MobileDevices {
        MobileDevices(debugger: workspace.debugger, targets: workspace.flutter, local: project.environment == .local,
                      android: $mobileAndroid, detached: detached, move: {
            if detached {
                (mobileAndroid ? androidPreview : iosPreview).prepareMove()
                deviceWindow.close()
                showsMobileDevices = true
            } else {
                openDeviceWindow()
            }
        }, close: {
            if detached { deviceWindow.close() } else { showsMobileDevices = false }
        }, logs: $deviceLogs, iosPreview: iosPreview, androidPreview: androidPreview)
    }

    /// The page with its toolbar and what it does as the mode, the project or the task changes.
    private var arranged: some View {
        page
        .toolbar { projectToolbar }
        .onChange(of: workspace.flutter.panelRequest?.id) {
            guard let request = workspace.flutter.panelRequest else { return }
            mobileAndroid = request.android
            if !deviceWindow.focus() { showsMobileDevices = true }
        }
        .inspector(isPresented: $showsMobileDevices) {
            devicePanel(detached: false)
            .id(devicePanelID)
            .inspectorColumnWidth(min: 400, ideal: 460, max: 680)
        }
        .onAppear {
            workspace.languages.appeared(in: languageWindowID)
            // The Agents/Editor switch went (2026-12-02): a project shows its tasks, files open beside them.
            mode = startMode ?? Self.home
            #if DEBUG
            // `-StudioMode editor` opens in that mode, for screenshots.
            if let forced = UserDefaults.standard.string(forKey: "StudioMode").flatMap(Mode.init) {
                mode = forced
                // Databases, Kubernetes and Team are there once the project's servers are read: asked again then.
                if forced.isResource {
                    Task {
                        try? await Task.sleep(for: .seconds(3))
                        mode = forced
                    }
                }
            }
            // `-StudioGit YES` opens Git on its changes, `-StudioGit history` on the history.
            // The repositories are read after the page appears, so it waits for them.
            if let which = UserDefaults.standard.string(forKey: "StudioGit") {
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    showGit(which == "history" ? .history : .changes)
                }
            }
            // `-StudioProjectWindow code|tasks` opens the project's Code or Tasks in a window of its own.
            if let which = UserDefaults.standard.string(forKey: "StudioProjectWindow"), startMode == nil, let openInWindow {
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    openInWindow(which == "code" ? .editor : .agents)
                }
            }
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
        .onChange(of: project.id) { mode = startMode ?? Self.home }
        .onChange(of: [hasGit, hasDatabases, hasKubernetes, hasTeam]) { leaveMissingPage() }
        .onChange(of: mode) { _, mode in
            // Git is no mode: it is a tab of the code's.
            if mode == .git {
                showGit()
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
        .onReceive(NotificationCenter.default.publisher(for: Self.showBoardNotification)) { note in
            guard note.object as? Project.ID == project.id else { return }
            codeTask = nil
            if taskID != nil { taskID = nil }
            mode = .agents
            if layout != .ide { activeTab = .tasks }
        }
        #if !EDITOR_ONLY
        .onReceive(NotificationCenter.default.publisher(for: Self.openTaskWorkspace)) { note in
            guard let id = note.object as? UUID, taskID == id || codeTask == id, chosenTask(id) != nil else { return }
            if layout == .modes { codeTask = id }
            mode = .editor
            showsChat = true
            returnToCode()
            workspace.runs.showTerminal()
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: Self.showTaskNotification)) { note in
            guard let id = note.object as? ProjectTask.ID, chosenTask(id) != nil else { return }
            taskID = id
            mode = .agents
            if layout != .ide { activeTab = .tasks }
        }
        .task(id: fileRoots) {
            guard project.environment == .local else { flutterRoot = nil; return }
            // Looked for once per set of folders: switching back to a project doesn't walk its folders again.
            // Still there: an app moved or deleted since is looked for again; one created since shows after a restart.
            if let known = Self.flutterApps[fileRoots],
               known.map({ FileManager.default.fileExists(atPath: $0.appending(path: "pubspec.yaml").path(percentEncoded: false)) }) ?? true {
                flutterRoot = known
                return
            }
            let found = await Self.flutterApp(in: fileRoots)
            Self.flutterApps[fileRoots] = .some(found)
            flutterRoot = found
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
            if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.string(forKey: "StudioMode") == nil, !UserDefaults.standard.bool(forKey: "StudioGit"), startMode != .editor { taskID = workspace.tasks.first(where: { $0.assignee == "lead" })?.id }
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
            if let path = UserDefaults.standard.string(forKey: "StudioOpenFile"), let root = fileRoots.first {
                show(root.appending(path: path))
                // `-StudioSplit right|down` splits the code with it; `-StudioSplitFile <path>` shows that file in the
                // other half.
                if let way = UserDefaults.standard.string(forKey: "StudioSplit") {
                    Task {
                        try? await Task.sleep(for: .seconds(1))
                        split.split(way == "down" ? .vertical : .horizontal, showing: root.appending(path: path))
                        if let other = UserDefaults.standard.string(forKey: "StudioSplitFile") { show(root.appending(path: other)) }
                    }
                }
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
            // `-StudioPanel project` shows the project's summary; `-StudioDiff <path in the main repository>`
            // shows that file's diff.
            if UserDefaults.standard.string(forKey: "StudioPanel") == "project" { showsProjectInfo = true }
            if let path = UserDefaults.standard.string(forKey: "StudioDiff") {
                try? await Task.sleep(for: .seconds(1.5))
                if let repository = workspace.changes.repositories.first, let file = repository.files.first(where: { $0.path == path }) {
                    workspace.changes.show(file, in: repository.root)
                }
            }
        }
        #endif
        .onChange(of: project.id) {
            assistantInput = nil
            editorTests = nil
            readingMode = nil
            // Each project keeps its open files, so another of its windows keeps them too.
            activeTab = .tasks
            gitDockOpen = false
            changesNavigator = false
            treeSelection = nil
            split.unsplit()
        }
        // A file closed in another window of the project goes here too.
        .onChange(of: files.urls) { _, urls in
            if let assistantInput, !urls.contains(assistantInput.url) { self.assistantInput = nil }
            for url in split.urls where !urls.contains(url) { split.forget(url) }
            if case .file(let url) = activeTab, !urls.contains(url) { activeTab = fallbackTab }
        }
        .focusedSceneValue(\.openTasksWindow, openInWindow.map { open in ProjectMenuAction { open(.agents) } })
        .focusedSceneValue(\.openCodeWindow, openInWindow.map { open in ProjectMenuAction { open(.editor) } })
        // In IDE the task's chat is beside the code; the tab stays.
        .onChange(of: taskID) { _, id in
            if layout != .ide, id != nil { activeTab = .tasks }
        }
        .focusedSceneValue(\.goToFile, fileRoots.isEmpty ? nil : ProjectMenuAction { showsGoToFile = true })
        .focusedSceneValue(\.saveAllFiles, files.urls.contains(where: files.isDirty) ? ProjectMenuAction {
            Task { await files.saveAll() }
        } : nil)
        .focusedSceneValue(\.findInFiles, fileRoots.isEmpty ? nil : ProjectMenuAction { showsFindInFiles = true })
        .focusedSceneValue(\.codeNavigation, codeNavigation)
        .sheet(item: $editorTests) { TestDraftSheet(draft: $0) }
        .background(DoubleShift { if codeVisible && navigationSheet == nil { navigationSheet = .init(kind: .palette(.everywhere)) } })
        .onChange(of: tabSnapshot) { _, snapshot in saveEditorSession(snapshot) }
        .onDisappear {
            deviceWindow.close()
            files.session.flush()
            workspace.languages.disappeared(in: languageWindowID)
        }
        // Run and Debug offer one repository's configurations: the one the files show alone, else the one whose
        // row or file is selected in the tree; nothing chosen, every repository's.
        .onChange(of: runScope, initial: true) { _, path in
            workspace.runs.repository = path
            workspace.debugger.repository = path
        }
        .onChange(of: activeTab) { _, tab in
            // Only a new diff request should follow its repository. A restored file can
            // appear after the user has already picked a branch in another repository.
            if case .file(let url) = tab {
                lastFile = url
                workspace.git.followFile(url.path(percentEncoded: false))
            }
        }
        // The middle never stands empty while there are tabs: in Code the Tasks tab isn't there, so a tab that
        // closes or a page that resets to it lands on one that is open.
        .onChange(of: activeTab) { _, tab in
            if tab == .tasks, layout == .modes, mode == .editor, !showsTasksTab { activeTab = fallbackTab }
        }
        .onChange(of: mode) { _, mode in
            if activeTab == .tasks, layout == .modes, mode == .editor, !showsTasksTab { activeTab = fallbackTab }
        }
        .task(id: project.id) {
            #if !EDITOR_ONLY
            workspace.mcp.connectIfNeeded()
            #endif
            workspace.debugger.reveal = { path, _ in
                let url = URL(filePath: path)
                show(url)
            }
            let debugger = workspace.debugger
            workspace.languages.apply = { [files] edits in await files.reviewEdits(edits) }
            workspace.languages.reveal = { location in
                let url = URL(filePath: location.path)
                show(url)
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
            // A tab picked in the main half: files open there again.
            split.isFocused = false
            // The tree follows the file in front — a tab picked, Go to File, a definition — as VS Code's does.
            if case .file(let url) = tab, treeSelection != url { treeSelection = url }
        }
    }

    // Only a selection made in the tree can replace a preview. Following a tab never opens a file.
    func openFromTree(_ url: URL) {
        treeSelection = url
        workspace.git.followFile(url.path(percentEncoded: false))
        if UserDefaults.standard.bool(forKey: "editor.previewTabs"), !files.urls.contains(url) {
            if let old = files.preview, !files.isDirty(old), !files.pinned.contains(old),
               !split.urls.contains(old), files.buffer(old)?.externalChange == nil { forceClose(old) }
            files.preview = url
        }
        show(url)
    }

    struct NavigationSheet: Identifiable {
        enum Kind {
            case palette(EditorAction)
            case layouts
            case refactor(EditorAction, URL, EditorRange)
            case information(String, String)
            case usages(symbol: String, url: URL, text: String, at: (line: Int, character: Int))
            case hierarchy(URL, String, (Int, Int), LanguageServer.Relation)
            case flutterColor(FlutterColor, String, DebugMarks)
            case declarations(URL, String, (line: Int, character: Int))
            case implementations(symbol: String, url: URL, text: String, at: (line: Int, character: Int))
            case fileSymbols(URL, text: String)
            case projectSymbols(near: URL?)
        }
        let id = UUID()
        let kind: Kind
    }
}
