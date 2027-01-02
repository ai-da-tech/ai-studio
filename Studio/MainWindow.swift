import CoreSpotlight
import Store
import StudioArt
import SwiftUI

/// A section of the main window. Projects and their tasks are listed after Inbox.
/// Feed, meetings, automations and memory return when their stages start (docs/ROADMAP.md).
enum SidebarItem: String, CaseIterable, Identifiable {
    case search, inbox, feed, chats, calls, automations, agents, providers, library, tools, messengers, models, servers, containers, sandboxes

    var id: Self { self }


    /// The sidebar's row this section is a tab of: setting up agents, or the machines they work on (docs/DESIGN.md).
    var setupGroup: SetupGroup? { SetupGroup.allCases.first { $0.items.contains(self) } }

    /// Posted with a section's raw value to open it in the main window, from Settings for one.
    static let openNotification = Notification.Name("StudioOpenSidebarSection")

    enum Destination {
        case section(SidebarItem)
        case addProject
        case newChat
        case task(Project.ID?, ProjectTask.ID)
    }

    // The menu bar survives closing the main window. Keep the request until the window can consume it.
    @MainActor static var pending: Destination?

    @MainActor static func show(_ item: SidebarItem, with openWindow: OpenWindowAction) {
        open(.section(item), with: openWindow)
    }

    @MainActor static func open(_ destination: Destination, with openWindow: OpenWindowAction) {
        pending = destination
        openWindow(id: "main")
        NSApp.activate()
        NotificationCenter.default.post(name: openNotification, object: nil)
    }

    @MainActor static func openTask(_ id: ProjectTask.ID) {
        pending = .task(nil, id)
        AppDelegate.current?.openMainWindow()
        NotificationCenter.default.post(name: openNotification, object: nil)
    }

    var title: LocalizedStringKey {
        switch self {
        case .search: "Search"
        case .inbox: "Inbox"
        case .feed: "Feed"
        case .chats: "Chats"
        case .calls: "Calls"
        case .automations: "Automations"
        case .agents: "Agents"
        case .providers: "Providers"
        // One word for its four tabs: "Rules, Skills & Templates" left Memory out (the check of 2026-12-14).
        case .library: "Library"
        case .tools: "Tools"
        case .messengers: "Messengers"
        case .models: "Local Models"
        case .servers: "Servers"
        case .containers: "Containers"
        case .sandboxes: "Sandboxes"
        }
    }

    /// The section's name in the command palette.
    var paletteTitle: String.LocalizationValue {
        switch self {
        case .search: "Search"
        case .inbox: "Inbox"
        case .feed: "Feed"
        case .chats: "Chats"
        case .calls: "Calls"
        case .automations: "Automations"
        case .agents: "Agents"
        case .providers: "Providers"
        // One word for its four tabs: "Rules, Skills & Templates" left Memory out (the check of 2026-12-14).
        case .library: "Library"
        case .tools: "Tools"
        case .messengers: "Messengers"
        case .models: "Local Models"
        case .servers: "Servers"
        case .containers: "Containers"
        case .sandboxes: "Sandboxes"
        }
    }

    var symbol: String {
        switch self {
        case .search: "magnifyingglass"
        case .inbox: "tray"
        case .feed: "list.bullet.rectangle"
        case .chats: "bubble.left.and.bubble.right"
        case .calls: "phone.and.waveform"
        case .automations: "clock.arrow.2.circlepath"
        case .agents: "person.2"
        case .providers: "key"
        case .library: "books.vertical"
        case .tools: "wrench.and.screwdriver"
        case .messengers: "paperplane"
        case .models: "cpu"
        case .servers: "server.rack"
        case .containers: "shippingbox"
        case .sandboxes: "checkerboard.shield"
        }
    }
}

/// A Setup row whose sections are tabs in the window's line. The machines — servers, containers, sandboxes and
/// models — are rows of their own (the user, 2026-12-11).
enum SetupGroup: CaseIterable {
    case agents

    /// The group's sections in their tabs' order; the first is the row's own.
    var items: [SidebarItem] {
        switch self {
        // Automations are back as scenarios on a schedule (the user, 2026-12-11), in the sidebar's first rows.
        // Providers and Library came from Settings and Edit Project, so everything about agents is
        // in one row (the user, 2026-12-13).
        case .agents: [.agents, .providers, .library, .tools, .messengers]
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .agents: "Agents"
        }
    }

    var symbol: String {
        switch self {
        case .agents: "person.2"
        }
    }
}

/// What the sidebar has selected: a section, a project, or one of its tasks.
enum SidebarSelection: Hashable {
    case section(SidebarItem)
    case project(Project.ID)
    case task(Project.ID, ProjectTask.ID)
    /// A chat outside projects, open on the Chats page.
    case chat(Chat.ID)

    var projectID: Project.ID? {
        switch self {
        case .section, .chat: nil
        case .project(let id), .task(let id, _): id
        }
    }
}

struct MainWindow: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let chats: ChatList
    let automations: Automations
    let calls: CallRecorder
    let serverJobs: ServerJobs
    /// Full-text search over chats and tasks; nil without a database.
    let history: HistorySearch?
    @State private var selection: SidebarSelection = .section(.inbox)
    /// The sidebar shown or hidden, with the toolbar's own button or ⌃⌘S.
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var showsNewProject = false
    @State private var editedProject: Project?
    @State private var newTaskProject: Project?
    @State private var showsMCPCatalog = false
    @State private var showsPalette = false
    @State private var showsOverview = false
    @State private var showsHealth = false
    @State private var showsCosts = false
    /// Counts ⇧⌘F presses, so the search page puts its field in focus again when it is open already.
    @State private var searchRequests = 0
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func toggleSidebar() {
        let next: NavigationSplitViewVisibility = columns == .detailOnly ? .all : .detailOnly
        // A task timeline reflows every visible reply at each intermediate width.
        let timeline: Bool
        switch selection {
        case .task, .chat: timeline = true
        default: timeline = false
        }
        if reduceMotion || timeline {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { columns = next }
        } else {
            withAnimation(.snappy) { columns = next }
        }
    }

    private func openPendingDestination() {
        guard let destination = SidebarItem.pending else { return }
        SidebarItem.pending = nil
        switch destination {
        case .section(let item):
            selection = .section(item)
        case .newChat:
            if let chat = chats.newChat() { selection = .chat(chat.id) }
        case .addProject:
            showsNewProject = true
        case .task(let projectID, let task):
            guard let project = projects.projects.first(where: { candidate in
                (projectID == nil || candidate.id == projectID) &&
                    workspaces.workspace(for: candidate).tasks.contains { $0.id == task }
            })?.id else {
                selection = .section(.inbox)
                return
            }
            selection = .task(project, task)
            NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: task)
        }
    }

    var body: some View {
        // The system's sidebar, as Xcode's: its glass, the window buttons above it, its own button in the toolbar
        // and its edge dragged to widen it.
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar(
                selection: $selection,
                projects: projects,
                workspaces: workspaces,
                chats: chats,
                openOverview: { showsOverview = true },
                editProject: { editedProject = $0 },
                newTask: { newTaskProject = $0 }
            )
            .background { SidebarDivider { columns = .detailOnly } }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            detail
                .environment(\.titleInTabs, {
                    if case .section(let item) = selection, let group = item.setupGroup { return group.items.count > 1 }
                    return false
                }())
                // Agents · Tools: first on the window's line, before the
                // page's title. In the middle it was centred in what the page's title and buttons leave, and moved
                // with every tab as they changed.
                .toolbar {
                    if case .section(let item) = selection, let group = item.setupGroup {
                        ToolbarItem(placement: .navigation) {
                            ModeTabs(selection: Binding(get: { item }, set: { selection = .section($0) }),
                                     tabs: group.items.map { ($0, $0.title) })
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
        .navigationTitle(title)
        // Each page names itself, a project in the middle of the toolbar.
        .toolbar(removing: .title)
        .frame(minWidth: 760, minHeight: 480)
        .background {
            Button("Open Command Palette") { showsPalette = true }
                .keyboardShortcut("k")
                .hidden()
            Button("Show or Hide the Sidebar") { toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .hidden()
        }
        .focusedSceneValue(\.fileActions, FileActions(
            addProject: { showsNewProject = true },
            openProject: {
                if let folder = projects.chooseFolder(prompt: String(localized: "Open")), let project = projects.addLocal(folder: folder) {
                    selection = .project(project.id)
                }
            },
            newChat: { if let chat = chats.newChat() { selection = .chat(chat.id) } }
        ))
        // Search Chats and Tasks: what was said in any chat or on any project's task.
        .focusedSceneValue(\.searchHistory, ProjectMenuAction {
            selection = .section(.search)
            searchRequests += 1
        })
        .sheet(isPresented: $showsHealth) {
            HealthCenter(workspaces: workspaces, jobs: serverJobs)
        }
        .sheet(isPresented: $showsCosts) {
            UsageCostSheet(projects: workspaces.workspaces.values.sorted { $0.project.name < $1.project.name })
        }
        .sheet(isPresented: $showsOverview) {
            StudioOverview(workspaces: workspaces, jobs: serverJobs) { project, task in
                showsOverview = false
                selection = .task(project, task)
            }
        }
        .sheet(isPresented: $showsPalette) {
            CommandPalette(items: paletteItems) { showsPalette = false }
        }
        // The first run shows the components being installed; `-StudioComponents YES` shows them for screenshots.
        .task {
            let defaults = UserDefaults.standard
            #if DEBUG
            let isScreenshotCopy = defaults.bool(forKey: "StudioDemo") || defaults.string(forKey: "StudioSection") != nil
            // `-StudioSimulator YES` opens the Simulator window.
            if defaults.bool(forKey: "StudioSimulator") { openWindow(id: "simulator") }
            // `-StudioOpenAbout YES` opens the About window, for screenshots.
            if defaults.bool(forKey: "StudioOpenAbout") { openWindow(id: "about") }
            // `-StudioSidebarCycle <n>` hides and shows the sidebar n times, 1.5 s apart, as its button does: for
            // sampling what the animation costs.
            let cycles = defaults.integer(forKey: "StudioSidebarCycle")
            if cycles > 0 {
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    // The frames while the sidebar moves, timed by the window's display link and written to
                    // `-StudioSoakReport`: how many came late, by how much.
                    let meter = FrameMeter(view: NSApp.windows.first { $0.canBecomeMain }?.contentView, trace: true)
                    defer { meter.stop() }
                    for _ in 0..<cycles * 2 {
                        meter.measuring = true
                        toggleSidebar()
                        try? await Task.sleep(for: .seconds(0.6))
                        meter.measuring = false
                        try? await Task.sleep(for: .seconds(0.9))
                    }
                    soakReport(meter.summary)
                }
            }
            guard defaults.bool(forKey: "StudioComponents") || (!isScreenshotCopy && ComponentSetup.shared.needsFirstRun) else { return }
            #else
            guard ComponentSetup.shared.needsFirstRun else { return }
            #endif
            openWindow(id: "components")
        }
        #if DEBUG
        // `-StudioShowNewProject YES` (or `setup`) opens the New Project window at launch, for screenshots.
        .onAppear {
            if UserDefaults.standard.string(forKey: "StudioShowNewProject") != nil { showsNewProject = true }
            // `-StudioShowMCPCatalog YES` opens the MCP server catalog, for screenshots.
            if UserDefaults.standard.bool(forKey: "StudioShowMCPCatalog") { showsMCPCatalog = true }
            // `-StudioSheet palette` opens the command palette.
            if DebugSheet.wants("palette") { showsPalette = true }
            if DebugSheet.wants("overview") || DebugSheet.wants("costs") { showsOverview = true }
            if DebugSheet.wants("health") {
                showsHealth = true
                if UserDefaults.standard.bool(forKey: "StudioDemo") { DebugSheet.snapshot(prefix: "health") }
            }
            // `-StudioSection inbox|agents|tools` opens that section.
            if let section = UserDefaults.standard.string(forKey: "StudioSection").flatMap(SidebarItem.init(rawValue:)) {
                selection = .section(section)
                if UserDefaults.standard.bool(forKey: "StudioDemo") { DebugSheet.snapshot(prefix: section.rawValue) }
            }
            // `-StudioNewTask YES` opens New Task on the first project.
            if UserDefaults.standard.bool(forKey: "StudioNewTask") {
                Task { try? await Task.sleep(for: .seconds(0.5)); newTaskProject = projects.projects.first }
            }
            // `-StudioChat YES` opens the latest chat.
            if UserDefaults.standard.bool(forKey: "StudioChat") {
                Task { try? await Task.sleep(for: .seconds(0.5)); if let chat = chats.chats.first { selection = .chat(chat.id) } }
            }
        }
        // `-StudioOpenSettings YES` opens the Settings window at launch.
        .task {
            guard UserDefaults.standard.bool(forKey: "StudioOpenSettings") else { return }
            try? await Task.sleep(for: .seconds(1))
            openSettings()
        }
        // `-StudioEditProject YES` opens the first project's Edit Project window once projects have loaded;
        // `-StudioSelectProject YES` opens its page.
        .task {
            let defaults = UserDefaults.standard
            guard defaults.bool(forKey: "StudioEditProject") || defaults.string(forKey: "StudioSelectProject") != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            for _ in 0..<40 where projects.projects.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            let wanted = defaults.string(forKey: "StudioDemoSSH") != nil ? projects.projects.first { $0.environment.kind == .ssh }
                : defaults.string(forKey: "StudioAddProject") != nil ? projects.projects.last
                // `-StudioSelectProject <name>` opens that project's page instead.
                : projects.projects.first { $0.name == defaults.string(forKey: "StudioSelectProject") }
            if let first = wanted ?? projects.projects.first {
                selection = .project(first.id)
                if defaults.bool(forKey: "StudioEditProject") { editedProject = first }
            }
        }
        #endif
        .sheet(isPresented: $showsNewProject) {
            NewProjectSheet(projects: projects) { project in
                showsNewProject = false
                if let project { selection = .project(project.id) }
            }
        }
        .sheet(item: $editedProject) { project in
            ProjectSettingsSheet(project: project, projects: projects) { editedProject = nil }
        }
        #if DEBUG
        // With `-StudioSheet newCluster` the Kubernetes preset's kubeconfig is a made-up path, so the sheet reads none.
        .sheet(isPresented: $showsMCPCatalog) {
            MCPCatalogSheet(takenNames: [], prefill: DebugSheet.wants("newCluster") ? ["kubernetes": ["KUBECONFIG": "/tmp/ai-studio-demo/kubeconfig"]] : [:]) { _ in showsMCPCatalog = false }
        }
        #endif
        .sheet(item: $newTaskProject) { project in
            NewTaskSheet(projectName: project.name) { title, details, files in
                if let title {
                    guard let task = workspaces.workspace(for: project).create(title: title, details: details, files: files) else { return }
                    selection = .task(project.id, task.id)
                }
                newTaskProject = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SidebarItem.openNotification)) { note in
            if let section = (note.object as? String).flatMap(SidebarItem.init(rawValue:)) {
                selection = .section(section)
            } else {
                openPendingDestination()
            }
        }
        .onAppear { openPendingDestination() }
        #if DEBUG
        // `tech.ai-da.studio.demo.nextTask`, posted from outside: the next task of the shown project opens, to time
        // switching between tasks without the mouse.
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("tech.ai-da.studio.demo.nextTask"))) { _ in
            guard let projectID = selection.projectID ?? projects.projects.first?.id, let project = projects.project(projectID) else { return }
            let tasks = workspaces.workspace(for: project).tasks
            guard !tasks.isEmpty else { return }
            let current = tasks.firstIndex { if case .task(_, let id) = selection { $0.id == id } else { false } } ?? -1
            selection = .task(project.id, tasks[(current + 1) % tasks.count].id)
        }
        #endif
        .onChange(of: projects.projects) {
            // A removed project's page has nothing left to show.
            if let id = selection.projectID, projects.project(id) == nil {
                selection = .section(.inbox)
            }
        }
        // A chat or a call chosen in Spotlight opens here.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let id = ChatSpotlight.chatID(from: activity), chats.chat(id) != nil { selection = .chat(id) }
            if let id = MeetingSpotlight.meetingID(from: activity) {
                calls.selected = id
                selection = .section(.calls)
            }
        }
        .onChange(of: chats.chats) { old, new in
            // A deleted chat gives way to its neighbour in the history, or to the Chats page when none is left.
            guard case .chat(let id) = selection, chats.chat(id) == nil else { return }
            let index = old.firstIndex { $0.id == id } ?? 0
            let neighbour = new.isEmpty ? nil : new[min(index, new.count - 1)]
            selection = neighbour.map { .chat($0.id) } ?? .section(.chats)
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .section(.search):
            HistorySearchPage(search: history, projects: projects, focusRequests: searchRequests) { hit in
                switch hit.kind {
                case .chat:
                    if chats.chat(hit.id) != nil { selection = .chat(hit.id) }
                case .task:
                    if let project = hit.projectID, projects.project(project) != nil { selection = .task(project, hit.id) }
                }
            }
        case .section(.inbox):
            InboxView(projects: projects, workspaces: workspaces) { project, task in selection = .task(project.id, task.id) }
        case .section(.agents):
            AgentsPage(projects: projects, workspaces: workspaces, editProject: { editedProject = $0 })
        case .section(.providers):
            ProvidersPage()
        case .section(.library):
            LibraryPage(projects: projects, workspaces: workspaces)
        case .section(.tools):
            ToolsPage(projects: projects, workspaces: workspaces)
        case .section(.messengers):
            SectionPage(title: "Messengers", subtitle: "Bots that pass a chat’s messages to the default agent") {
                MessengersSettings()
            }
        case .section(.servers):
            ServersPage(projects: projects)
        case .section(.models):
            LocalModelsSettings()
                .navigationTitle("Local Models")
        case .section(.containers):
            ContainersPage()
        case .section(.sandboxes):
            SandboxesSection(projects: projects)
        case .section(.feed):
            FeedView(automations: automations, jobs: serverJobs, projects: projects, manage: { selection = .section(.automations) }) { project, task in selection = .task(project.id, task.id) } openChat: { chat in selection = .chat(chat.id) }
        case .section(.automations):
            AutomationsPage(automations: automations, jobs: serverJobs, projects: projects)
        case .section(.calls):
            CallsPage(calls: calls, projects: projects, workspaces: workspaces)
        case .section(.chats), .chat:
            ChatsPage(list: chats, selected: { if case .chat(let id) = selection { id } else { nil } }()) { selection = .chat($0) }
        case .project(let id), .task(let id, _):
            if let project = projects.project(id) {
                ProjectView(
                    project: project,
                    projects: projects,
                    workspace: workspaces.workspace(for: project),
                    taskID: taskSelection(in: project),
                    edit: { editedProject = project },
                    newTask: { newTaskProject = project },
                    openInWindow: { mode in openWindow(id: "project", value: ProjectWindowTarget(project: project.id, code: mode == .editor)) }
                )
                .id(project.id)
            } else {
                InboxView(projects: projects, workspaces: workspaces) { project, task in selection = .task(project.id, task.id) }
            }
        }
    }

    /// Everything ⌘K can reach: actions first, then sections, chats, projects and every task.
    private var paletteItems: [PaletteItem] {
        var items: [PaletteItem] = [
            PaletteItem(id: "costs", title: String(localized: "Cost Center"), subtitle: String(localized: "Token usage"), symbol: "chart.bar") { showsCosts = true },
            PaletteItem(id: "health", title: String(localized: "Health Center"), subtitle: String(localized: "Engines and logs"), symbol: "waveform.path.ecg") { showsHealth = true },
            PaletteItem(id: "overview", title: String(localized: "Mission Control"), subtitle: String(localized: "Activity and usage"), symbol: "gauge.with.dots.needle.67percent") { showsOverview = true },
            PaletteItem(id: "new-chat", title: String(localized: "New Chat"), subtitle: "⌘N", symbol: "plus.bubble") {
                if let chat = chats.newChat() { selection = .chat(chat.id) }
            },
            PaletteItem(id: "new-project", title: String(localized: "Add Project…"), subtitle: "⇧⌘N", symbol: "folder.badge.plus") { showsNewProject = true },
            PaletteItem(id: "settings", title: String(localized: "Settings…"), subtitle: "⌘,", symbol: "gearshape") { openSettings() },
            PaletteItem(id: "record-call", title: calls.isRecording ? String(localized: "Stop Recording the Call") : String(localized: "Record a Call"),
                        subtitle: "", symbol: calls.isRecording ? "stop.circle" : "record.circle") {
                if !calls.isRecording { selection = .section(.calls) }
                calls.toggle()
                AppDelegate.current?.callWatcher?.showForRecording()
            },
        ]
        for project in projects.projects {
            items.append(PaletteItem(id: "new-task-\(project.id)", title: String(localized: "New Task in \(project.name)…"), subtitle: "", symbol: "plus.circle") { newTaskProject = project })
        }
        for item in SidebarItem.allCases {
            items.append(PaletteItem(id: "section-\(item.rawValue)", title: String(localized: item.paletteTitle), subtitle: String(localized: "Section"), symbol: item.symbol) { selection = .section(item) })
        }
        for chat in chats.chats {
            items.append(PaletteItem(id: "chat-\(chat.id)", title: chat.title, subtitle: String(localized: "Chat"), symbol: "bubble.left") { selection = .chat(chat.id) })
        }
        for project in projects.projects {
            items.append(PaletteItem(id: "project-\(project.id)", title: project.name, subtitle: String(localized: "Project"), symbol: project.environment.symbol) { selection = .project(project.id) })
            for task in workspaces.workspace(for: project).tasks {
                items.append(PaletteItem(id: "task-\(task.id)", title: task.title, subtitle: project.name + (task.source.label.map { " · " + $0 } ?? ""), symbol: "checklist") {
                    selection = .task(project.id, task.id)
                })
            }
        }
        return items
    }

    /// The selected task of `project`, as a binding the project page can change.
    private func taskSelection(in project: Project) -> Binding<ProjectTask.ID?> {
        Binding(
            get: { if case .task(_, let task) = selection { task } else { nil } },
            set: { selection = $0.map { .task(project.id, $0) } ?? .project(project.id) }
        )
    }

    private var title: Text {
        switch selection {
        case .section(let item): Text(item.title)
        case .project(let id), .task(let id, _): Text(verbatim: projects.project(id)?.name ?? "")
        case .chat: Text("Chats")
        }
    }
}

/// The window's sidebar: the sections, projects and what runs now.
private struct Sidebar: View {
    @Binding var selection: SidebarSelection
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let chats: ChatList
    let openOverview: () -> Void
    let editProject: (Project) -> Void
    let newTask: (Project) -> Void
    @State private var expandedTasks = Set<UUID>()
    @State private var keyboardTarget: SidebarSelection?
    @FocusState private var projectListFocused: Bool
    @State private var collapsed: Set<Project.ID> = []
    /// The tab each Setup row showed last, so coming back to the row opens it again.
    @State private var lastTab: [SetupGroup: SidebarItem] = [:]
    /// The Setup list's height, as its rows lay out.
    @State private var setupHeight: CGFloat = 220

    /// The project's page on its task board: posted once the page is there, for a project just chosen.
    private func showBoard(of id: Project.ID) {
        Task { @MainActor in
            NotificationCenter.default.post(name: ProjectView.showBoardNotification, object: id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: listSelection) {
                Section {
                    // What was said in any chat or on any task, found by its words (⇧⌘F).
                    row(.search)
                    row(.inbox)
                    row(.feed)
                    row(.chats)
                    // Calls back as a module of their own (the user, 2026-12-16): heard, hinted, summed up, made tasks.
                    row(.calls)
                    // Its own row beside Feed, where its results go: as a tab of Agents nobody found it (the user,
                    // 2026-12-14: "I didn't find where to create a new automation").
                    row(.automations)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded { openAutomations() })
                        .accessibilityAction { openAutomations() }
                }
                Section {
                    // Each project opens into its tasks, as worktrees do in Orca.
                    ForEach(projects.projects) { project in
                        DisclosureGroup(isExpanded: expansion(of: project.id)) {
                            ProjectTaskRows(workspace: workspaces.workspace(for: project), expanded: $expandedTasks)
                                .transaction { $0.animation = nil }
                        } label: {
                            ProjectLabel(project: project)
                                // The same row clicked again changes no selection: the board comes back all the same.
                                // On the label only, so a task's row under it opens that task.
                                .simultaneousGesture(TapGesture().onEnded { showBoard(of: project.id) })
                                .contextMenu {
                                    Button("Edit Project…") { editProject(project) }
                                    // In the project's sandbox, on its SSH host or on this Mac — where the project is.
                                    Button("Open Terminal") {
                                        selection = .project(project.id)
                                        workspaces.workspace(for: project).runs.showTerminal()
                                    }
                                    if !project.localFolders.isEmpty {
                                        OpenInEditorItems(folders: project.localFolders)
                                        Button("Show in Finder") { projects.revealInFinder(project) }
                                    }
                                    Divider()
                                    Button("Remove from AI Studio") {
                                        workspaces.forget(project.id)
                                        projects.remove(project)
                                    }
                                }
                        }
                        .tag(SidebarSelection.project(project.id))
                    }
                    if let error = projects.errorMessage {
                        Text(verbatim: error)
                            .foregroundStyle(StudioColor.failure)
                            .selectionDisabled()
                    }
                    if projects.projects.isEmpty {
                        Text("File → Add Project… or Open Project…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .selectionDisabled()
                    }
                } header: {
                    GroupLabel("Projects")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            // ⌥⌘← folds every project, ⌥⌘→ opens them all; ⌘⇧E comes here from a page without a navigator.
            .treeKeys(all: { open in withAnimation(.snappy) { collapsed = open ? [] : Set(projects.projects.map(\.id)) } })
            .focused($projectListFocused)
            .navigatorFocusTarget(sidebar: true)
            // A single arrow press opens immediately. Coalesce only auto-repeated moves.
            .task(id: keyboardTarget) {
                guard let target = keyboardTarget, case .task(let project, let id) = target else { return }
                let previous = selection
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                guard !Task.isCancelled, keyboardTarget == target else { return }
                keyboardTarget = nil
                guard selection == previous, workspaces.workspaces[project]?.task(id) != nil else { return }
                selection = target
            }
            .onChange(of: selection) { old, new in
                keyboardTarget = nil
                if case .section(let item) = new, let group = item.setupGroup { lastTab[group] = item }
                if case .project(let id) = new, old.projectID != id { showBoard(of: id) }
            }
            // Setup under the projects, held at the bottom: they grow with their tasks and scroll, Setup stays where it
            // is (docs/DESIGN.md; the user, 2026-12-11).
            Divider().padding(.horizontal, 14)
            List(selection: listSelection) {
                Section {
                    // The list above leaves room for its projects' disclosure; these line up with its rows.
                    Group {
                        ForEach(SetupGroup.allCases, id: \.self) { group in
                            Label(group.title, systemImage: group.symbol)
                                .tag(SidebarSelection.section(group.items[0]))
                        }
                        row(.servers)
                        row(.containers)
                        row(.sandboxes)
                        row(.models)
                    }
                    .padding(.leading, 10)
                } header: {
                    GroupLabel("Setup")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                if height > 0 { setupHeight = height }
            }
            .frame(height: setupHeight)
            ActivityCard(projects: projects, workspaces: workspaces, openOverview: openOverview, openInbox: { selection = .section(.inbox) }, openTask: { project, task in selection = .task(project.id, task.id) })
                .padding(10)
        }
    }

    /// Keep selection on the deepest visible row of the open branch.
    private var selectedRow: UUID? {
        guard case .task(let project, let id) = selection,
              let workspace = workspaces.workspaces[project], let task = workspace.task(id) else { return nil }
        return KanbanSettings.sidebarSelection(task, expanded: expandedTasks, lookup: workspace.task)
    }

    private func openAutomations() {
        keyboardTarget = nil
        selection = .section(.automations)
    }

    /// Chat and setup pages share a sidebar row with their siblings.
    private var listSelection: Binding<SidebarSelection?> {
        Binding(
            get: {
                if let keyboardTarget { return keyboardTarget }
                if case .task(let project, _) = selection, let selectedRow { return .task(project, selectedRow) }
                if case .chat = selection { return .section(.chats) }
                if case .section(let item) = selection, let group = item.setupGroup { return .section(group.items[0]) }
                return selection
            },
            set: { new in
                guard let new else { return }
                // The last row before the projects can become the list's fallback when task rows
                // disappear. Only keyboard navigation uses the binding to open it. Clicks and
                // accessibility activation go through the row itself.
                if new == .section(.automations) {
                    guard projectListFocused, NSApp.currentEvent?.type == .keyDown else { return }
                    openAutomations()
                    return
                }
                if case .task = new, let event = NSApp.currentEvent, event.type == .keyDown,
                   event.isARepeat, [125, 126].contains(event.keyCode) {
                    keyboardTarget = new
                    return
                }
                keyboardTarget = nil
                if new == .section(.chats), case .chat = selection { return }
                if case .section(let item) = new, let group = item.setupGroup {
                    if case .section(let shown) = selection, shown.setupGroup == group { return }
                    selection = .section(lastTab[group] ?? item)
                    return
                }
                selection = new
            }
        )
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .tag(SidebarSelection.section(item))
    }

    private func expansion(of id: Project.ID) -> Binding<Bool> {
        Binding(
            get: { !collapsed.contains(id) },
            set: { open in if open { collapsed.remove(id) } else { collapsed.insert(id) } }
        )
    }
}

/// Group all visible roots by tracker, newest first within each group.
// Not wrapped in .equatable(): the list then took the rows for part of the project's row, and choosing the project
// highlighted its tasks with it (the user, 2026-12-14).
private struct ProjectTaskRows: View {
    let workspace: TaskWorkspace
    @Binding var expanded: Set<UUID>

    /// Top tasks by tracker — Jira, GitLab, AI Studio's own — newest first, each followed by its subtasks and theirs,
    /// indented by depth.
    private func groups(_ top: [ProjectTask]) -> [(tracker: String, rows: [(task: ProjectTask, depth: Int)])] {
        let byTracker = Dictionary(grouping: top, by: workspace.tracker(of:))
        return byTracker.keys.sorted { ($0.isEmpty ? 1 : 0, $0) < ($1.isEmpty ? 1 : 0, $1) }.map { ($0, KanbanSettings.rows(byTracker[$0] ?? [], expanded: expanded, children: workspace.subtasks)) }
    }

    var body: some View {
        let activity = workspace.branchActivity
        let roots = KanbanSettings.sidebarRoots(workspace.boardRoots(keepsDoneDays: 0)) { workspace.matchesTracker($0) }
        let groups = groups(roots)
        ForEach(groups, id: \.tracker) { group in
            if groups.count > 1 {
                Text(verbatim: "\(group.tracker.isEmpty ? String(localized: "AI Studio") : group.tracker) · \(group.rows.filter { $0.depth == 0 }.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .selectionDisabled()
            }
            ForEach(group.rows, id: \.task.id) { row in
                taskRow(row, activity: activity[row.task.id] ?? .init())
            }
        }
    }

    private func taskRow(_ row: (task: ProjectTask, depth: Int), activity: KanbanSettings.Activity) -> some View {
        let task = row.task
        return HStack(spacing: 8) {
            if row.depth > 0 {
                Rectangle()
                    .fill(StudioColor.hairline)
                    .frame(width: 1, height: 16)
                    .padding(.leading, 3 + CGFloat(min(row.depth - 1, 6)) * 12)
            }
            if !workspace.subtasks(of: task.id).isEmpty {
                Button {
                    if !expanded.insert(task.id).inserted { expanded.remove(task.id) }
                } label: {
                    Image(systemName: expanded.contains(task.id) ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Subtasks")
                .help("Subtasks")
            } else {
                // Keep sibling status dots aligned even when only one task has a disclosure button.
                Color.clear.frame(width: 14, height: 18)
                    .accessibilityHidden(true)
            }
            let news = row.depth == 0 ? activity.news : 0
            TaskActivityDot(indicator: activity.indicator(for: task.status))
            SidebarTaskTitle(title: task.title, nested: row.depth > 0,
                             news: news, origin: TaskOrigin(task, sources: workspace.project.taskSources))
        }
        .help(activity.approval.map { Text(verbatim: $0) } ?? (activity.failed && !activity.working
              ? Text("Agent stopped with an error")
              : activity.working && !workspace.isWorking(task.id)
              ? Text("An agent is working")
              : workspace.isWorking(task.id)
              ? Text("\(task.title) — @\(task.assignee ?? "agent") is working")
              : workspace.finishedUnseen(task.id)
              ? Text("\(task.title) — the agent finished; open it to see")
              : Text(verbatim: task.assignee.map { "\(task.title) — @\($0)" } ?? task.title)))
        .opacity(task.status == .done ? 0.55 : 1)
        .tag(SidebarSelection.task(workspace.project.id, task.id))
        // Clicked even when it is already the one chosen: its project shows it on Tasks, from Code or Git too.
        .simultaneousGesture(TapGesture().onEnded {
            NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: task.id)
        })
        .modifier(TaskRowMenu(task: task, workspace: workspace))
    }
}

/// Keep the same line breaks when opening a task clears its unread count.
private struct SidebarTaskTitle: View {
    let title: String
    let nested: Bool
    let news: Int
    let origin: TaskOrigin?
    @State private var lastNews = 0

    var body: some View {
        let label = Text(verbatim: title)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .font(nested ? .callout : .body)
        let count = news > 0 ? news : lastNews
        Group {
            if count > 0 || origin != nil {
                let badges = HStack(spacing: 6) {
                    if let origin { TaskOriginBadge(origin: origin, compact: true).fixedSize() }
                    if count > 0 {
                        TrackerNewsBadge(count: count, compact: true)
                            .opacity(news > 0 ? 1 : 0)
                            .accessibilityHidden(news == 0)
                            .allowsHitTesting(news > 0)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { label.fixedSize(); Spacer(minLength: 4); badges }
                    VStack(alignment: .leading, spacing: 3) { label; badges }
                }
            } else {
                label
            }
        }
        .onChange(of: news, initial: true) { _, value in
            if value > 0 { lastNews = value }
        }
    }
}

/// A sidebar task's menu — rename, status, delete — with the rename sheet it opens.
private struct TaskRowMenu: ViewModifier {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @State private var renaming: ProjectTask?

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("Rename…") { renaming = task }
                Menu("Status") {
                    ForEach(TaskStatus.allCases, id: \.self) { status in
                        Button(status.title) { workspace.setStatus(status, of: task) }
                    }
                }
                Divider()
                Button("Delete Task", role: .destructive) { workspace.remove(task) }
            }
            .renamingTask($renaming, in: workspace)
    }
}

/// A project in the sidebar.
private struct ProjectLabel: View {
    let project: Project

    var body: some View {
        Label(project.name, systemImage: project.environment.symbol)
    }
}

/// A sidebar group's name.
private struct GroupLabel: View {
    let title: LocalizedStringKey
    /// A "+" at the group's right edge, for a new item.
    var add: (help: LocalizedStringKey, shortcut: KeyEquivalent?, action: () -> Void)?

    init(_ title: LocalizedStringKey, add: (help: LocalizedStringKey, shortcut: KeyEquivalent?, action: () -> Void)? = nil) {
        self.title = title
        self.add = add
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let add {
                let button = Button(action: add.action) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(add.help)
                .accessibilityLabel(add.help)
                if let key = add.shortcut { button.keyboardShortcut(key, modifiers: .command) } else { button }
            }
        }
        .padding(.trailing, 4)
    }
}

/// Who works on what now, and what waits for the user, across projects: the sidebar's foot and the menu bar menu show it.
@MainActor
enum AgentActivity {
    static func families(projects: ProjectList, workspaces: TaskWorkspaces) -> [KanbanSettings.Family<Project>] {
        let approvals = Set(workspaces.workspaces.values.flatMap { $0.pendingRequests().map(\.task.id) })
        return KanbanSettings.families(items(projects: projects, workspaces: workspaces), approvals: approvals) { project, id in
            workspaces.workspaces[project.id]?.task(id)
        }
    }

    /// Waiting for the user first, then the newest.
    private static func items(projects: ProjectList, workspaces: TaskWorkspaces) -> [(project: Project, task: ProjectTask)] {
        var items: [(project: Project, task: ProjectTask)] = []
        for project in projects.projects {
            // Agents' work: a tracker's task a person has in progress, with no agent on it, isn't. Only projects
            // already open: making one's workspace here, while a view draws, started its syncing from inside it.
            guard let workspace = workspaces.workspaces[project.id] else { continue }
            for task in workspace.tasks
            where (task.status == .running || task.status == .waiting) && (task.assignee != nil || task.trackerState == nil) {
                items.append((project, task))
            }
        }
        return items.sorted(by: comesFirst)
    }

    /// Waiting for the user first, then the newest: by when a task was made, not when it last changed, so rows keep
    /// their places while agents work (docs/DESIGN.md).
    private static func comesFirst(_ a: (project: Project, task: ProjectTask), _ b: (project: Project, task: ProjectTask)) -> Bool {
        let aWaits = a.task.status == .waiting, bWaits = b.task.status == .waiting
        if aWaits != bWaits { return aWaits }
        // Made at the same moment (a plan's subtasks are): by ID, so they never swap between redraws.
        if a.task.createdAt != b.task.createdAt { return a.task.createdAt > b.task.createdAt }
        return a.task.id.uuidString < b.task.id.uuidString
    }


}

/// What runs now, at the foot of the sidebar: agents at work and tasks waiting for the user, across projects.
private struct ActivityCard: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let openOverview: () -> Void
    let openInbox: () -> Void
    let openTask: (Project, ProjectTask) -> Void

    var body: some View {
        let items = AgentActivity.families(projects: projects, workspaces: workspaces)
        let requests = projects.projects.flatMap { workspaces.workspaces[$0.id]?.pendingRequests() ?? [] }
        let running = items.filter(\.runningOnly).count
        // This button opens Inbox, which counts individual tasks, even in a running family.
        // Avoid opening inactive workspaces (and starting their trackers) while drawing.
        let waiting = projects.projects.reduce(0) { count, project in
            count + (workspaces.workspaces[project.id]?.waitingCount ?? 0)
        }
        let busy = items.contains(where: \.running)
        HStack(spacing: 8) {
            Button(action: openInbox) {
                HStack(spacing: 8) {
                    HaloMark(isThinking: busy)
                        .frame(width: 16, height: 16)
                        .opacity(items.isEmpty ? 0.5 : 1)
                    VStack(alignment: .leading, spacing: 2) {
                        if items.isEmpty && waiting == 0 { Text("No agents running").foregroundStyle(.secondary) }
                        if waiting > 0 { Text("Waiting for you: \(waiting)") }
                        if running > 0 { Text("Working now: \(running)") }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Inbox")
            Button("Mission Control", systemImage: "gauge.with.dots.needle.67percent", action: openOverview)
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .help("Mission Control")
            if !requests.isEmpty {
                let count = requests.reduce(0) { $0 + $1.count }
                Menu {
                    ForEach(requests) { request in
                        Button { openTask(request.project, request.task) } label: {
                            Text(verbatim: "\(request.project.name) · \(request.task.title) — @\(request.approval.requester) · \(request.approval.spec.name) (\(request.count))")
                        }
                    }
                } label: {
                    Label { Text(verbatim: count.formatted()) } icon: { Image(systemName: "hand.raised.fill") }
                        .foregroundStyle(.yellow)
                }
                .help("Requests (\(count))")
                .accessibilityLabel(Text("Requests (\(count))"))
                .menuStyle(.borderlessButton).fixedSize()
            }
            if !items.isEmpty {
                Menu {
                    ForEach(items, id: \.task.id) { item in
                        Button { openTask(item.project, item.task) } label: {
                            Label {
                                Text(verbatim: item.task.title + " — " + item.project.name)
                            } icon: {
                                Image(systemName: item.hasApproval ? "hand.raised.fill" : item.runningOnly ? "play.fill" : "checkmark.circle.fill")
                            }
                        }
                    }
                } label: {
                    Label("Active Tasks", systemImage: "chevron.down")
                        .labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Active Tasks")
            }
        }
        .font(.caption)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

#if DEBUG
extension DebugSheet {
    @MainActor static func snapshot(prefix: String) {
        guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "\(prefix)-\(index).png"))
            }
        }
    }
}
#endif
