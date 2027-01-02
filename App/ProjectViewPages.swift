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
import SourceControl

/// The project page's middle: the open file, Go to File and Find in Files, the Git, Databases and Kubernetes pages, the runs under them.
extension ProjectView {
    @ViewBuilder
    func navigationView(_ sheet: NavigationSheet) -> some View {
        let languages = workspace.languages
        let roots = fileRoots.map { $0.path(percentEncoded: false) }
        let close = { navigationSheet = nil }
        switch sheet.kind {
        case .hierarchy(let url, let text, let point, let relation):
            EditorHierarchy(languages: languages, url: url, text: text, point: point, relation: relation, close: close)
        case .flutterColor(let literal, let original, let marks):
            FlutterColorEditor(literal: literal, original: original, marks: marks, close: close)
        case .layouts: PanelProfiles(project: self, close: close)
        case .refactor(let action, let url, let range):
            if let buffer = files.buffer(url) {
                RefactorSheet(action: action, buffer: buffer, range: range, languages: languages, close: close)
            }
        case .palette(let action):
            EditorSearch(project: self, action: action, close: close)
        case .information(let title, let text):
            VStack(alignment: .leading) {
                Text(verbatim: title).font(.headline)
                ScrollView {
                    Text(verbatim: text).font(.code()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction) }
            }.padding().frame(width: 620, height: 380)
        case .usages(let symbol, let url, let text, let at):
            CodeUsagesSheet(title: symbol.isEmpty ? String(localized: "Usages") : String(localized: "Usages of \(symbol)"), roots: roots,
                            load: { try await languages.usages(url, text: text, at: at) }, open: languages.go, close: close)
        case .declarations(let url, let text, let at):
            CodeUsagesSheet(title: String(localized: "Go to Declaration"), roots: roots,
                            load: { try await languages.declarations(url, text: text, at: at) }, opensSingle: true, open: languages.go, close: close)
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
    var codeNavigation: CodeNavigation? {
        let languages = workspace.languages
        var navigation = CodeNavigation()
        navigation.panelProfiles = { navigationSheet = .init(kind: .layouts) }
        if focusedCodeURL != nil {
            navigation.zen = { readingMode = readingMode == .zen ? nil : .zen }
            navigation.focusCode = { readingMode = readingMode == .focusCode ? nil : .focusCode }
            navigation.presentCode = { readingMode = readingMode == .presentCode ? nil : .presentCode }
        }
        navigation.everywhere = { navigationSheet = .init(kind: .palette(.everywhere)) }
        navigation.recentFiles = { navigationSheet = .init(kind: .palette(.recentFiles)) }
        navigation.recentPlaces = { navigationSheet = .init(kind: .palette(.recentPlaces)) }
        navigation.bookmarks = { navigationSheet = .init(kind: .palette(.bookmarks)) }
        navigation.switchTabs = { navigationSheet = .init(kind: .palette(.switchTabs)) }
        if !files.closed.isEmpty {
            navigation.reopen = { if let url = files.closed.first { files.closed.removeFirst(); show(url) } }
        }
        if !languages.backStack.isEmpty { navigation.back = { languages.goBack() } }
        if !languages.forwardStack.isEmpty { navigation.forward = { languages.goForward() } }
        guard let url = focusedCodeURL, let buffer = files.buffer(url) else { return navigation }
        let path = url.path(percentEncoded: false)
        let marks = workspace.debugger.marks(for: path)
        navigation.goToLine = {
            guard let answer = TextPrompt.ask(String(localized: "Go to Line"), detail: String(localized: "A line, or line:column."), value: "") else { return }
            let parts = answer.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let line = parts.first, line > 0 else { return }
            languages.go(to: EditorLocation(path: path, line: line - 1, character: max((parts.count > 1 ? parts[1] : 1) - 1, 0)))
        }
        let cursor = { marks.cursor ?? (0, 0) }
        navigation.bookmark = { let at = cursor(); files.session.toggle(.init(url, at.0, at.1)) }
        navigation.assist = { startAssistant(url, line: cursor().0) }
        navigation.nextIssue = { moveToIssue(url, at: cursor(), forward: true) }
        navigation.prevIssue = { moveToIssue(url, at: cursor(), forward: false) }
        navigation.definition = { goToDefinition(url, buffer, cursor()) }
        navigation.declaration = { navigationSheet = .init(kind: .declarations(url, buffer.text, cursor())) }
        navigation.usages = { showReferences(url, buffer, cursor(), implementations: false) }
        navigation.implementations = { showReferences(url, buffer, cursor(), implementations: true) }
        guard languages.main(for: path) != nil else { return navigation }
        let refactor: (EditorAction) -> Void = { action in
            guard let range = languages.editor(for: url, text: buffer.text)?.selectedRange else { return }
            navigationSheet = .init(kind: .refactor(action, url, range))
        }
        navigation.refactor = { refactor(.refactor) }
        navigation.extractVariable = { refactor(.extractVariable) }
        navigation.extractConstant = { refactor(.extractConstant) }
        navigation.extractMethod = { refactor(.extractMethod) }
        navigation.inlineVariable = { refactor(.inlineVariable) }
        navigation.imports = { refactor(.imports) }
        navigation.quickDoc = { showInfo(.quickDoc, url, buffer, cursor()) }
        navigation.parameters = { showInfo(.parameters, url, buffer, cursor()) }
        navigation.peek = { showInfo(.peek, url, buffer, cursor()) }
        navigation.fileSymbols = { navigationSheet = NavigationSheet(kind: .fileSymbols(url, text: buffer.text)) }
        navigation.workspaceSymbols = { navigationSheet = NavigationSheet(kind: .projectSymbols(near: url)) }
        return navigation
    }

    private func goToDefinition(_ url: URL, _ buffer: FileBuffer, _ at: (Int, Int)) {
        let languages = workspace.languages
        Task {
            if let first = await languages.definitions(url, text: buffer.text, at: at).first {
                languages.go(to: first)
            } else {
                let message = languages.main(for: url.path(percentEncoded: false)) == nil
                    ? String(localized: "No language server runs for this file.")
                    : String(localized: "The language server returned no definition.")
                navigationSheet = .init(kind: .information(EditorAction.definition.title, message))
            }
        }
    }

    func showReferences(_ url: URL, _ buffer: FileBuffer, _ at: (Int, Int), implementations: Bool) {
        let symbol = Self.word(in: buffer.text, at: at)
        navigationSheet = .init(kind: implementations
            ? .implementations(symbol: symbol, url: url, text: buffer.text, at: at)
            : .usages(symbol: symbol, url: url, text: buffer.text, at: at))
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

    /// Opens `url` in the half clicked last: the other one when the code is split and it was, else the main one.
    func show(_ url: URL) {
        // Only an open request navigates. Session restore and tab maintenance stay in the background.
        if layout == .modes { mode = .editor }
        else if mode.isResource { mode = modeBeforeGit.isResource ? Self.home : modeBeforeGit }
        let isNew = !files.urls.contains(url)
        files.open(url)
        if showsSplit, split.isFocused {
            split.open(url, isNew: isNew)
        } else {
            split.showInMain(url)
            activeTab = .file(url)
        }
    }

    /// The main half's file tabs: the open files but those moved to the other half.
    var mainFiles: [URL] {
        files.urls.filter { !split.hiddenInMain.contains($0) }
    }

    /// The main half's tab bar: the task, its files and the diff.
    var tabBar: some View {
        VStack(spacing: 0) {
            TabBar(files: files, task: layout == .unified ? chosenTask : nil, showsTasks: showsTasksTab, git: hasGit && workspace.git.showsPage && codeLayout == .compact ? changedFiles : nil, active: $activeTab,
                   hidden: split.hiddenInMain, isSplit: split.isOn, splitAction: splitAction, diffAction: diffAction,
                   trash: project.environment == .local ? { trashTarget = $0 } : nil, close: close) {
                workspace.git.showsPage = false
                if activeTab == .git { activeTab = showsTasksTab ? .tasks : fallbackTab }
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
    }

    /// A main tab's Split Right, Split Down, Open in the Other Half or Move to the Other Half.
    func splitAction(_ url: URL, _ action: EditorSplit.Action) {
        switch action {
        case .main: split.moveToMain(url); activeTab = .file(url); split.isFocused = false
        case .right: split.split(.horizontal, showing: url)
        case .down: split.split(.vertical, showing: url)
        case .open: split.add(url); split.isFocused = true
        case .move:
            split.moveHere(url)
            if activeTab == .file(url) { activeTab = fallbackTab }
            split.isFocused = true
        }
    }

    /// ⌘\: splits the code to the right with the file in front, or closes the split.
    func toggleSplit() {
        if split.isOn {
            split.unsplit()
        } else if case .file(let url) = activeTab {
            split.split(.horizontal, showing: url)
        }
    }

    /// The split shows where the code does: not on the Tasks side of Tasks | Code, nor on a resource's page.
    var showsSplit: Bool {
        split.isOn && codeVisible && !(codeLayout == .studio && shownTab == .git)
    }

    /// Closes a tab of the other half; the file closes too when the main half doesn't show it.
    func closeInSplit(_ urls: [URL]) {
        let lastCopies = urls.filter { split.hiddenInMain.contains($0) }
        for url in urls where !lastCopies.contains(url) { split.close(url) }
        closeLastCopies(lastCopies)
    }

    /// Opens a file Go to File found, in the code.
    func openFound(_ file: IndexedFile) {
        let url = URL(filePath: file.root).appending(path: file.path)
        show(url)
    }

    /// Opens the file of a line Find in Files found, at that line.
    func openMatch(_ match: TextMatch) {
        openFound(match.file)
        let path = URL(filePath: match.root).appending(path: match.path).path(percentEncoded: false)
        workspace.debugger.marks(for: path).reveal(line: match.line)
    }

    /// Closes a tab, asking first when its file has unsaved changes.
    func close(_ url: URL) {
        close([url])
    }

    /// Closes tabs; those with unsaved changes wait for one question about all of them.
    func close(_ urls: [URL]) {
        // A file the other half shows only leaves the main half.
        let kept = urls.filter { split.keepsOpen($0) }
        if case .file(let url) = activeTab, kept.contains(url) { activeTab = fallbackTab }
        closeLastCopies(urls.filter { !kept.contains($0) })
    }

    private func closeLastCopies(_ urls: [URL]) {
        let dirty = urls.filter(files.isDirty)
        for url in urls where !dirty.contains(url) { forceClose(url) }
        for url in dirty { files.buffer(url)?.confirmingClose = true }
        closing = dirty
    }

    var closingTitle: Text {
        closing.count == 1
            ? Text("Save changes to \(closing[0].lastPathComponent)?")
            : Text("Save changes to \(closing.count) files?")
    }

    /// A page of its own — Git, Databases, Kubernetes — or back to where the project was before any of them.
    func toggle(_ page: Mode) {
        if mode == page {
            mode = modeBeforeGit
        } else {
            if !mode.isResource { modeBeforeGit = mode }
            mode = page
        }
    }

    /// ⌘9: Git's tab among the code's; again, back to the file it was opened over.
    func toggleGit() {
        if gitDockOpen, !mode.isResource {
            gitDockOpen = false
        } else if workspace.git.showsPage, shownTab == .git {
            returnToCode()
        } else {
            showGit()
        }
    }

    /// Shows Git — a tab among the code's — on its changes or its history; on the side it showed last, unsaid.
    func showGit(_ part: ProjectGit.Part? = nil) {
        guard hasGit else { return }
        if layout == .modes || mode.isResource { mode = layout == .modes ? .editor : modeBeforeGit }
        if mode.isResource { mode = Self.home }
        if let part { workspace.git.part = part }
        if codeLayout == .ide || gitDockOpen {
            if activeTab == .git || activeTab == .tasks { activeTab = fileToShow.map(Tab.file) ?? .tasks }
            workspace.runs.showsPanel = false
            gitDockOpen = true
        } else {
            if codeLayout == .compact && workspace.git.part == .changes {
                changesNavigator = true
                showsPanel = true
            }
            workspace.git.showsPage = true
            activeTab = .git
        }
    }

    /// A changed file's way to its diff: shown in Git's changes, as a click on the file there does. nil for a file with
    /// no change, or while the project has no repository.
    func diffAction(for url: URL) -> (() -> Void)? {
        let path = FileTree.key(url)
        guard hasGit, workspace.changes.decorations.files[path] != nil else { return nil }
        return { [changes = workspace.changes] in
            guard let change = changes.change(at: path) else { return }
            changes.show(change.file, in: change.root)
        }
    }

    /// What keeps Git and the diff with what the user looks at.
    func followingGit(_ content: some View) -> some View {
        content
            // A repository shown alone in the files is the one Git is about: its branch by the project's name, its log.
            .onChange(of: focusedRoot) { _, root in
                if let root { workspace.git.followFile(root.path(percentEncoded: false)) }
            }
            // A diff asked for from anywhere — a task's changed file, the tree — is Git's, on its changes.
            .onChange(of: workspace.changes.asked) {
                guard let shown = workspace.changes.shown else { return }
                // Git goes to the diff's repository, whose changes the page then lists.
                if workspace.git.followsFiles { workspace.git.followFile(shown.root) }
                else { workspace.git.selectRepository(shown.root) }
                showGit(.changes)
            }
    }

    /// The file the code shows when it comes back: the one shown last while it is open, else the first.
    var fileToShow: URL? {
        if let lastFile, mainFiles.contains(lastFile) { return lastFile }
        return mainFiles.first
    }

    /// The tab shown when the one in front goes and Tasks isn't one: a file, else the diff.
    var fallbackTab: Tab {
        if let fileToShow { return .file(fileToShow) }
        if hasGit, workspace.git.showsPage, codeLayout != .ide { return .git }
        return .tasks
    }

    func forceClose(_ url: URL) {
        guard let index = mainFiles.firstIndex(of: url) ?? files.urls.firstIndex(of: url) else { return }
        files.close(url)
        split.forget(url)
        workspace.languages.closed(url)
        if activeTab == .file(url) {
            let shown = mainFiles
            activeTab = shown.isEmpty ? fallbackTab : .file(shown[min(index, shown.count - 1)])
        }
        if treeSelection == url { treeSelection = nil }
    }


    /// The center with the run panel under it when it is shown.
    var centerWithRuns: some View {
        withRuns { middle }
    }

    /// A page with the run panel (runs, debugger, terminal) under it when it is shown: tasks and code, and Git,
    /// Databases and Kubernetes too, so ⌘J works on every page.
    func withRuns<Page: View>(@ViewBuilder _ page: () -> Page) -> some View {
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

    /// The code, split in two halves when it is: the main one with its tab bar, and the other.
    @ViewBuilder var center: some View {
        if showsSplit, let axis = split.axis {
            RememberedSplit(storageKey: "EditorSplitFraction", minLeading: 180, minTrailing: 180, vertical: axis == .vertical) {
                VStack(spacing: 0) {
                    if showsTabBar { tabBar }
                    centerPages
                }
            } trailing: {
                VStack(spacing: 0) {
                    SplitTabBar(split: split, files: files, moveHere: { splitAction($0, .move) }, diffAction: diffAction, close: closeInSplit)
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    if let url = split.active {
                        fileViewer(url, inSplit: true) { file in
                            split.isFocused = true
                            show(file)
                        }
                        .id(url)
                    }
                }
            }
        } else {
            centerPages
        }
    }

    /// An open file's page, opening the files it links to with `openFile`.
    func fileViewer(_ url: URL, inSplit: Bool = false, openFile: @escaping (URL) -> Void) -> some View {
        FileViewer(
            url: url, root: fileRoots.first { url.path.hasPrefix($0.path) } ?? url.deletingLastPathComponent(), files: files,
            closeFile: { if inSplit { closeInSplit([url]) } else { close(url) } }, marks: marks(for: url),
            editorTarget: EditorTarget(path: url.path(percentEncoded: false), line: workspace.debugger.marks(for: url.path(percentEncoded: false)).executionLine, environment: project.environment),
            entryActions: { entryActions(url, $0) }, flutter: workspace.flutter, languages: workspace.languages,
            run: { [runs = workspace.runs] in runs.run($0) }, showDiff: diffAction(for: url), openFile: openFile
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let input = assistantInput, input.url == url, let buffer = files.buffer(url),
               !showsSplit || inSplit == split.isFocused {
                EditorAssistant(project: self, buffer: buffer, input: input).id(input.id)
            }
        }
        .background {
            if let buffer = files.buffer(url) {
                FileAnnotations(project: self, buffer: buffer, marks: workspace.debugger.marks(for: url.path(percentEncoded: false)))
            }
        }
    }

    /// The chosen task, or the way to one; and the open file over it.
    var centerPages: some View {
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
                fileViewer(url) { file in
                    split.isFocused = false
                    show(file)
                }
                .opacity(shownTab == activeTab ? 1 : 0)
                .allowsHitTesting(shownTab == activeTab)
                .disabled(shownTab != activeTab)
            }
            if hasGit, workspace.git.showsPage, codeLayout != .ide {
                gitWorkspace
                    // Another project's Git is another page: read anew, nothing kept from the last one.
                    .id(ObjectIdentifier(workspace.git))
                    .background(.background)
                    .opacity(shownTab == .git ? 1 : 0)
                    .allowsHitTesting(shownTab == .git)
                    .disabled(shownTab != .git)
            }
        }
    }

    /// A changed file's diff, on Git's Changes.
    func diffPage(_ shown: ProjectChanges.Shown) -> some View {
        DiffView(shown: shown, editorTarget: shown.file.kind == .deleted ? nil : EditorTarget(
            path: (shown.root as NSString).appendingPathComponent(shown.file.path),
            line: shown.diff?.lines.first { $0.kind == .added }?.newNumber, environment: project.environment
        ), open: shown.file.kind == .deleted ? nil : {
            let url = URL(filePath: (shown.root as NSString).appendingPathComponent(shown.file.path))
            show(url)
        }, changes: workspace.changes, sendBack: sendBack(for: shown), settle: settle(shown))
    }

    /// A conflicted file's Merge… window, from its diff.
    func settle(_ shown: ProjectChanges.Shown) -> (() -> Void)? {
        guard shown.file.kind == .conflicted else { return nil }
        let git = workspace.git
        return { git.settling = shown.file.path }
    }

    /// The chosen task, or the board; AI Studio Code shows its code instead.
    @ViewBuilder var tasksPage: some View {
        #if EDITOR_ONLY
        EditorHome(hasFiles: !files.urls.isEmpty)
        #else
        if layout != .ide, let id = taskID, let task = workspace.task(id) {
            TaskDetail(task: task, workspace: workspace, open: { taskID = $0 }, showsPanel: showsTaskPanelToggle && showsTaskPanel)
        } else if workspace.tasks.isEmpty {
            NoTaskChosen(hasTasks: false, workspace: workspace, addSource: addSource, create: newTask)
        } else {
            TaskBoard(workspace: workspace, addSource: addSource, open: { taskID = $0 }, newTask: newTask)
        }
        #endif
    }

    /// A note about a changed file for the chosen task's agent, sent as the next message in the task.
    func sendBack(for shown: ProjectChanges.Shown) -> ((String) -> Void)? {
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
    func marks(for url: URL) -> DebugMarks {
        let path = url.path(percentEncoded: false)
        let marks = workspace.debugger.marks(for: path)
        marks.showFlutterColors = url.pathExtension == "dart"
        marks.navigationItems = { line, column in
            guard let buffer = files.buffer(url) else { return [] }
            let at = (line, column)
            var items: [NSMenuItem] = [
                ClosureMenuItem(EditorAction.definition.title) { goToDefinition(url, buffer, at) },
                ClosureMenuItem(String(localized: "Go to Declaration")) { navigationSheet = .init(kind: .declarations(url, buffer.text, at)) },
                ClosureMenuItem(EditorAction.implementations.title) { showReferences(url, buffer, at, implementations: true) },
                ClosureMenuItem(EditorAction.usages.title) { showReferences(url, buffer, at, implementations: false) }
            ]
            let hierarchy = NSMenuItem(title: String(localized: "Hierarchy"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for relation in LanguageServer.Relation.allCases {
                submenu.addItem(ClosureMenuItem(relation.title) {
                    navigationSheet = .init(kind: .hierarchy(url, buffer.text, at, relation))
                })
            }
            hierarchy.submenu = submenu
            items.append(hierarchy)
            if url.pathExtension == "dart" {
                items.append(ClosureMenuItem(String(localized: "Widget actions")) {
                    let range = EditorRange(startLine: line, startCharacter: column, endLine: line, endCharacter: column)
                    navigationSheet = .init(kind: .refactor(.fixes, url, range))
                })
                let original = buffer.text
                if let literal = FlutterColor.at(line: line, column: column, in: original) {
                    let item = ClosureMenuItem(String(localized: "Edit Flutter color…")) {
                        navigationSheet = .init(kind: .flutterColor(literal, original, workspace.debugger.marks(for: path)))
                    }
                    item.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                        .withSymbolConfiguration(.init(paletteColors: [literal.swatch]))
                    items.append(item)
                }
            }
            return items
        }
        marks.contextItems = { line in
            guard let buffer = files.buffer(url) else { return [] }
            let problem = workspace.languages.problems[path]?.first { $0.start.line <= line && line <= $0.end.line }
            var items: [NSMenuItem] = [ClosureMenuItem(EditorAction.assist.title) { startAssistant(url, line: line) }]
            if let problem {
                items.append(ClosureMenuItem(String(localized: "Explain Problem")) { startAssistant(url, line: line, problem: problem.message) })
            }
            items.append(ClosureMenuItem(String(localized: "Generate Tests")) {
                let input = editorInput(buffer, line: line)
                editorTests = TestDraft(file: url.lastPathComponent, source: input.selected)
            })
            return items
        }
        marks.moved = { [weak session = files.session] line, column in
            let place = EditorSession.Place(url, line, column)
            if session?.state.cursors[url] != place { session?.state.cursors[url] = place }
        }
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
    func entryActions(_ url: URL, _ entry: EntryPoint) -> [EntryAction] {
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
}
