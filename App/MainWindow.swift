import CoreSpotlight
import Store
import StudioArt
import SwiftUI

/// A section of the main window. Projects and their tasks are listed after Inbox.
/// Feed, meetings, automations and memory return when their stages start (docs/ROADMAP.md).
enum SidebarItem: String, CaseIterable, Identifiable {
    case inbox, feed, chats, calls, automations, agents, tools, models, servers, containers, sandboxes

    var id: Self { self }

    /// Calls are shown again (the user, 2026-12-06, after hiding them on 2026-12-01); `-StudioCalls NO` hides the
    /// section, its menu bar item and its place in ⌘K.
    static var showsCalls: Bool { UserDefaults.standard.object(forKey: "StudioCalls") as? Bool ?? true }

    /// Sections the user works in, then sections that set AI Studio up.
    static let setup: [Self] = [.automations, .agents, .tools, .models, .servers, .containers, .sandboxes]

    /// Posted with a section's raw value to open it in the main window, from Settings for one.
    static let openNotification = Notification.Name("StudioOpenSidebarSection")

    var title: LocalizedStringKey {
        switch self {
        case .inbox: "Inbox"
        case .feed: "Feed"
        case .chats: "Chats"
        case .calls: "Calls"
        case .automations: "Automations"
        case .agents: "Agents"
        case .tools: "Tools"
        case .models: "Models"
        case .servers: "Servers"
        case .containers: "Containers"
        case .sandboxes: "Sandboxes"
        }
    }

    /// The section's name in the command palette.
    var paletteTitle: String.LocalizationValue {
        switch self {
        case .inbox: "Inbox"
        case .feed: "Feed"
        case .chats: "Chats"
        case .calls: "Calls"
        case .automations: "Automations"
        case .agents: "Agents"
        case .tools: "Tools"
        case .models: "Models on This Mac"
        case .servers: "Servers"
        case .containers: "Containers"
        case .sandboxes: "Sandboxes"
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .feed: "list.bullet.rectangle"
        case .chats: "bubble.left.and.bubble.right"
        case .calls: "phone.and.waveform"
        case .automations: "clock.arrow.2.circlepath"
        case .agents: "person.2"
        case .tools: "wrench.and.screwdriver"
        case .models: "cpu"
        case .servers: "server.rack"
        case .containers: "shippingbox"
        case .sandboxes: "checkerboard.shield"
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
    @State private var selection: SidebarSelection = .section(.inbox)
    @State private var showsSidebar = true
    @State private var showsNewProject = false
    @State private var editedProject: Project?
    @State private var newTaskProject: Project?
    @State private var showsMCPCatalog = false
    @State private var showsPalette = false
    /// The sidebar's width, dragged at its right edge and remembered.
    @AppStorage("SidebarWidth") private var sidebarWidth = 300.0
    @State private var dragStartWidth: Double?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    /// A strip along the sidebar's right edge that widens or narrows it; a double click goes back to the usual width.
    private var sidebarHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStartWidth ?? sidebarWidth
                        dragStartWidth = start
                        sidebarWidth = min(max(start + drag.translation.width, 220), 520)
                    }
                    .onEnded { _ in dragStartWidth = nil }
            )
            .onTapGesture(count: 2) { sidebarWidth = 300 }
            .offset(x: 4)
            .accessibilityLabel("Sidebar width")
    }

    var body: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                Sidebar(
                    selection: $selection,
                    projects: projects,
                    workspaces: workspaces,
                    chats: chats,
                    editProject: { editedProject = $0 },
                    newTask: { newTaskProject = $0 }
                )
                    .frame(width: sidebarWidth)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(alignment: .trailing) { sidebarHandle }
                    .padding(Sidebar.panelInset)
                    // The panel floats from the window's top edge and holds the window buttons, as macOS 26 sidebars do.
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            detail
        }
        // Outside the panel, so it goes the moment the panel starts to slide away and the toolbar's button
        // takes its place — never both at once.
        .background {
            // The panel's right edge, from the window's left: its own padding and width.
            TitlebarSidebarButton(visible: showsSidebar, trailingEdge: Sidebar.panelInset + sidebarWidth - 8) {
                withAnimation(.snappy) { showsSidebar = false }
            }
        }
        .navigationTitle(title)
        .toolbar(removing: .title)
        .toolbar {
            // Always there, so the title bar keeps one height and macOS lines the button up with the window's own
            // buttons and passes it the clicks there.
            // With the sidebar shown its own button hides it, at the panel's edge in the title bar (`TitlebarSidebarButton`);
            // the empty item keeps the toolbar, so the window's buttons stay where they are.
            ToolbarItem(placement: .navigation) {
                if showsSidebar {
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                } else {
                    Button {
                        withAnimation(.snappy) { showsSidebar = true }
                    } label: {
                        Label("Sidebar", systemImage: "sidebar.left")
                    }
                    .help("Show the sidebar (⌃⌘S)")
                }
            }
            .sharedBackgroundVisibility(showsSidebar ? .hidden : .automatic)
        }
        .frame(minWidth: 760, minHeight: 480)
        .background {
            Button("Open Command Palette") { showsPalette = true }
                .keyboardShortcut("k")
                .hidden()
            Button("Show or Hide the Sidebar") { withAnimation(.snappy) { showsSidebar.toggle() } }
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
        .sheet(isPresented: $showsPalette) {
            CommandPalette(items: paletteItems) { showsPalette = false }
        }
        .containerBackground(for: .window) { StudioBackdrop() }
        // The first run shows the components being installed; `-StudioComponents YES` shows them for screenshots.
        .task {
            let defaults = UserDefaults.standard
            #if DEBUG
            let isScreenshotCopy = defaults.bool(forKey: "StudioDemo") || defaults.string(forKey: "StudioSection") != nil
            // `-StudioSimulator YES` opens the Simulator window.
            if defaults.bool(forKey: "StudioSimulator") { openWindow(id: "simulator") }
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
            // `-StudioSection inbox|agents|tools` opens that section.
            if let section = UserDefaults.standard.string(forKey: "StudioSection").flatMap(SidebarItem.init(rawValue:)) { selection = .section(section) }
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
        .sheet(isPresented: $showsMCPCatalog) { MCPCatalogSheet(takenNames: []) { _ in showsMCPCatalog = false } }
        #endif
        .sheet(item: $newTaskProject) { project in
            NewTaskSheet { title, details, files in
                newTaskProject = nil
                if let title, let task = workspaces.workspace(for: project).create(title: title, details: details) {
                    TaskAttachments.set(files, of: task.id)
                    selection = .task(project.id, task.id)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SidebarItem.openNotification)) { note in
            if let section = (note.object as? String).flatMap(SidebarItem.init(rawValue:)) { selection = .section(section) }
        }
        .onChange(of: projects.projects) {
            // A removed project's page has nothing left to show.
            if let id = selection.projectID, projects.project(id) == nil {
                selection = .section(.inbox)
            }
        }
        // A chat chosen in Spotlight opens here.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let id = ChatSpotlight.chatID(from: activity), chats.chat(id) != nil { selection = .chat(id) }
            if SidebarItem.showsCalls, let id = MeetingSpotlight.meetingID(from: activity) {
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
        case .section(.inbox):
            InboxView(projects: projects, workspaces: workspaces) { project, task in selection = .task(project.id, task.id) }
        case .section(.agents):
            AgentsPage()
        case .section(.tools):
            ToolsPage(projects: projects, workspaces: workspaces)
        case .section(.servers):
            ServersPage(projects: projects)
        case .section(.models):
            LocalModelsSettings()
                .navigationTitle("Models")
        case .section(.containers):
            ContainersPage()
        case .section(.sandboxes):
            SandboxesSection(projects: projects)
        case .section(.feed):
            FeedView(automations: automations) { project, task in selection = .task(project.id, task.id) } openChat: { chat in selection = .chat(chat.id) }
        case .section(.automations):
            AutomationsPage(automations: automations, projects: projects)
        case .section(.calls):
            CallsPage(calls: calls)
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
                    newTask: { newTaskProject = project }
                )
            } else {
                InboxView(projects: projects, workspaces: workspaces) { project, task in selection = .task(project.id, task.id) }
            }
        }
    }

    /// Everything ⌘K can reach: actions first, then sections, chats, projects and every task.
    private var paletteItems: [PaletteItem] {
        var items: [PaletteItem] = [
            PaletteItem(id: "new-chat", title: String(localized: "New Chat"), subtitle: "⌘N", symbol: "plus.bubble") {
                if let chat = chats.newChat() { selection = .chat(chat.id) }
            },
            PaletteItem(id: "new-project", title: String(localized: "Add Project…"), subtitle: "⇧⌘N", symbol: "folder.badge.plus") { showsNewProject = true },
            PaletteItem(id: "settings", title: String(localized: "Settings…"), subtitle: "⌘,", symbol: "gearshape") { openSettings() },
        ]
        for project in projects.projects {
            items.append(PaletteItem(id: "new-task-\(project.id)", title: String(localized: "New Task in \(project.name)…"), subtitle: "", symbol: "plus.circle") { newTaskProject = project })
        }
        for item in SidebarItem.allCases where item != .calls || SidebarItem.showsCalls {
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

/// The floating glass sidebar: room for the window buttons, the wordmark, the sections, projects and what runs now.
private struct Sidebar: View {
    @Binding var selection: SidebarSelection
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let chats: ChatList
    let editProject: (Project) -> Void
    let newTask: (Project) -> Void
    @State private var collapsed: Set<Project.ID> = []
    /// The gap between the window's top edge and the floating panel's.
    static let panelInset: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Room for the window's buttons and the toolbar's sidebar button above the wordmark.
            Color.clear.frame(height: 46)
            SidebarBrand()
            List(selection: listSelection) {
                Section {
                    row(.inbox)
                    row(.feed)
                    row(.chats)
                    if SidebarItem.showsCalls { row(.calls) }
                }
                Section {
                    // Each project opens into its tasks, as worktrees do in Orca.
                    ForEach(projects.projects) { project in
                        DisclosureGroup(isExpanded: expansion(of: project.id)) {
                            ProjectTaskRows(workspace: workspaces.workspace(for: project))
                        } label: {
                            ProjectLabel(project: project)
                                .contextMenu {
                                    Button("Edit Project…") { editProject(project) }
                                    // In the project's sandbox, on its SSH host or on this Mac — where the project is.
                                    Button("Open Terminal") {
                                        selection = .project(project.id)
                                        workspaces.workspace(for: project).runs.showTerminal()
                                    }
                                    if !project.localFolders.isEmpty {
                                        Button("Show in Finder") { projects.revealInFinder(project) }
                                    }
                                    Divider()
                                    Button("Remove from AI Studio") { projects.remove(project) }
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
                Section {
                    ForEach(SidebarItem.setup) { row($0) }
                } header: {
                    GroupLabel("Setup")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            ActivityCard(projects: projects, workspaces: workspaces, openInbox: { selection = .section(.inbox) }, openTask: { project, task in selection = .task(project.id, task.id) })
                .padding(10)
        }
    }

    /// The list's selection: an open chat shows as the Chats row, and choosing that row keeps the chat open.
    private var listSelection: Binding<SidebarSelection?> {
        Binding(
            get: { if case .chat = selection { .section(.chats) } else { selection } },
            set: { new in
                guard let new else { return }
                if new == .section(.chats), case .chat = selection { return }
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

/// A project's tasks under it in the sidebar: what needs the user first, finished ones last and dimmed.
private struct ProjectTaskRows: View {
    let workspace: TaskWorkspace

    private static let order: [TaskStatus] = [.waiting, .review, .running, .queued, .done]

    /// Top tasks by tracker — Jira, GitLab, AI Studio's own — then by status, each followed by its subtasks and
    /// theirs, indented by depth.
    private var groups: [(tracker: String, rows: [(task: ProjectTask, depth: Int)])] {
        let ids = Set(workspace.tasks.map(\.id))
        let top = workspace.tasks.filter { ($0.parentID.map { !ids.contains($0) } ?? true) && workspace.isShown($0) }
        func rows(of tasks: [ProjectTask]) -> [(task: ProjectTask, depth: Int)] {
            var result: [(task: ProjectTask, depth: Int)] = []
            func add(_ task: ProjectTask, depth: Int) {
                result.append((task, depth))
                // Depth is capped so a cycle in old data can't run away.
                guard depth < 8 else { return }
                for child in workspace.subtasks(of: task.id) { add(child, depth: depth + 1) }
            }
            for task in Self.order.flatMap({ status in tasks.filter { $0.status == status } }) { add(task, depth: 0) }
            return result
        }
        let byTracker = Dictionary(grouping: top, by: workspace.tracker(of:))
        return byTracker.keys.sorted { ($0.isEmpty ? 1 : 0, $0) < ($1.isEmpty ? 1 : 0, $1) }.map { ($0, rows(of: byTracker[$0] ?? [])) }
    }

    var body: some View {
        let groups = groups
        ForEach(groups, id: \.tracker) { group in
            if groups.count > 1 {
                Text(verbatim: "\(group.tracker.isEmpty ? String(localized: "AI Studio") : group.tracker) · \(group.rows.filter { $0.depth == 0 }.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .selectionDisabled()
            }
            ForEach(group.rows, id: \.task.id) { row in
                taskRow(row)
            }
        }
    }

    private func taskRow(_ row: (task: ProjectTask, depth: Int)) -> some View {
        let task = row.task
        return HStack(spacing: 8) {
            if row.depth > 0 {
                Rectangle()
                    .fill(StudioColor.hairline)
                    .frame(width: 1, height: 16)
                    .padding(.leading, 3 + CGFloat(row.depth - 1) * 12)
            }
            StatusDot(status: task.status)
            Text(verbatim: task.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .font(row.depth > 0 ? .callout : .body)
            if let origin = TaskOrigin(task, sources: workspace.project.taskSources) {
                Spacer(minLength: 4)
                // The number stays whole; the title is what gets shortened.
                TaskOriginBadge(origin: origin)
                    .fixedSize()
            }
        }
        .help(Text(verbatim: task.assignee.map { "\(task.title) — @\($0)" } ?? task.title))
        .opacity(task.status == .done ? 0.55 : 1)
        .tag(SidebarSelection.task(workspace.project.id, task.id))
        // Clicked even when it is already the one chosen: its project shows it on Tasks, from Code or Git too.
        .simultaneousGesture(TapGesture().onEnded {
            NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: task.id)
        })
        .contextMenu {
            Menu("Status") {
                ForEach(TaskStatus.allCases, id: \.self) { status in
                    Button(status.title) { workspace.setStatus(status, of: task) }
                }
            }
            Divider()
            Button("Delete Task", role: .destructive) { workspace.remove(task) }
        }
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

/// What runs now, at the foot of the sidebar: agents at work and tasks waiting for the user, across projects.
private struct ActivityCard: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let openInbox: () -> Void
    let openTask: (Project, ProjectTask) -> Void

    /// Who works on what now, and what waits for the user, newest first.
    private var active: [(project: Project, task: ProjectTask)] {
        var items: [(project: Project, task: ProjectTask)] = []
        for project in projects.projects {
            for task in workspaces.workspace(for: project).tasks where task.status == .running || task.status == .waiting {
                items.append((project, task))
            }
        }
        return items.sorted(by: Self.comesFirst)
    }

    /// Waiting for the user first, then the latest.
    private static func comesFirst(_ a: (project: Project, task: ProjectTask), _ b: (project: Project, task: ProjectTask)) -> Bool {
        let aWaits = a.task.status == .waiting, bWaits = b.task.status == .waiting
        if aWaits != bWaits { return aWaits }
        return a.task.updatedAt > b.task.updatedAt
    }

    var body: some View {
        let items = active
        let running = items.filter { $0.task.status == .running }.count
        VStack(alignment: .leading, spacing: 6) {
            Button(action: openInbox) {
                HStack(spacing: 8) {
                    HaloMark(isThinking: running > 0)
                        .frame(width: 16, height: 16)
                        .opacity(running > 0 ? 1 : 0.5)
                    Text(items.isEmpty ? "No agents running" : running > 0 ? "Working now: \(running)" : "Waiting for you")
                        .foregroundStyle(items.isEmpty ? .secondary : .primary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Inbox")
            ForEach(items.prefix(4), id: \.task.id) { item in
                Button { openTask(item.project, item.task) } label: {
                    HStack(spacing: 6) {
                        if let agent = item.task.assignee {
                            AgentAvatar(agentID: agent, size: 14)
                        } else {
                            StatusDot(status: item.task.status)
                        }
                        Text(verbatim: item.task.title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                        if item.task.status == .waiting {
                            Image(systemName: "hand.raised.fill")
                                .foregroundStyle(StudioColor.waiting)
                                .help("Waits for you")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: "\(item.project.name)" + (item.task.assignee.map { " · @\($0)" } ?? "")))
            }
            if items.count > 4 {
                Text("And \(items.count - 4) more").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.hairline))
    }
}

/// The product's name atop the sidebar: by day on a card of the ai-da sky, by night plain, as JetBrains' own.
private struct SidebarBrand: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let onSky = colorScheme == .light
        HStack(spacing: 10) {
            // The app's own icon, the ai-da brand's.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            // The product name, rounded like the letters of the ai-da mark.
            Text(verbatim: "ai studio")
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .foregroundStyle(onSky ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            Spacer()
            Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                .font(.caption2)
                .foregroundStyle(onSky ? AnyShapeStyle(.white.opacity(0.75)) : AnyShapeStyle(.tertiary))
        }
        .padding(.horizontal, onSky ? 12 : 16)
        .padding(.vertical, onSky ? 11 : 0)
        .background {
            if onSky {
                SkyGround().clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(.horizontal, onSky ? 10 : 0)
        .padding(.bottom, onSky ? 8 : 6)
    }
}

/// The round glass button that hides the sidebar, as Photos has it: at the panel's right edge on the line of the
/// window's own buttons. It lives in the title bar beside them, as the title bar takes the clicks there, and is centred
/// on them wherever macOS puts them. Gone with the panel.
private struct TitlebarSidebarButton: NSViewRepresentable {
    /// Whether the panel shows; the button is there only then.
    let visible: Bool
    /// Where the button's right edge goes, from the window's left edge.
    let trailingEdge: CGFloat
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let anchor = AnchorView()
        let coordinator = context.coordinator
        coordinator.action = action
        coordinator.trailingEdge = trailingEdge
        coordinator.visible = visible
        anchor.joined = { [weak coordinator] window in
            guard let coordinator, coordinator.visible else { return }
            coordinator.install(in: window)
        }
        return anchor
    }

    func updateNSView(_ anchor: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.action = action
        coordinator.trailingEdge = trailingEdge
        coordinator.visible = visible
        if visible { coordinator.install(in: anchor.window) } else { coordinator.remove() }
    }

    static func dismantleNSView(_ anchor: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    /// Says when it is in a window.
    final class AnchorView: NSView {
        var joined: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            joined?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var action: (() -> Void)?
        var visible = true
        var trailingEdge: CGFloat = 0 {
            didSet { leading?.constant = trailingEdge - Self.size }
        }
        private var glass: NSGlassEffectView?
        private var leading: NSLayoutConstraint?
        static let size: CGFloat = 30

        func install(in window: NSWindow?) {
            guard let window, let close = window.standardWindowButton(.closeButton), let bar = close.superview else { return }
            if let glass, glass.superview === bar { return }
            remove()
            let symbol = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: String(localized: "Hide the sidebar"))?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
            let button = NSButton(image: symbol ?? NSImage(), target: self, action: #selector(press))
            button.isBordered = false
            button.contentTintColor = .labelColor
            button.toolTip = String(localized: "Hide the sidebar (⌃⌘S)")
            let glass = NSGlassEffectView()
            glass.cornerRadius = Self.size / 2
            glass.contentView = button
            glass.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(glass)
            let leading = glass.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: trailingEdge - Self.size)
            NSLayoutConstraint.activate([
                glass.widthAnchor.constraint(equalToConstant: Self.size),
                glass.heightAnchor.constraint(equalToConstant: Self.size),
                glass.centerYAnchor.constraint(equalTo: close.centerYAnchor),
                leading,
            ])
            self.glass = glass
            self.leading = leading
        }

        func remove() {
            glass?.removeFromSuperview()
            glass = nil
            leading = nil
        }

        @objc private func press() { action?() }
    }
}
