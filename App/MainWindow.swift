import Store
import StudioArt
import SwiftUI

/// A section of the main window. Projects and their tasks are listed between Inbox and Chats.
/// Feed, meetings, automations and memory return when their stages start (docs/ROADMAP.md).
enum SidebarItem: String, CaseIterable, Identifiable {
    case inbox, chats, agents, tools

    var id: Self { self }

    /// Sections the user works in, then sections that set AI Studio up.
    static let setup: [Self] = [.agents, .tools]

    var title: LocalizedStringKey {
        switch self {
        case .inbox: "Inbox"
        case .chats: "Chats"
        case .agents: "Agents"
        case .tools: "Tools"
        }
    }

    /// One line under the title saying what the section is for.
    var subtitle: LocalizedStringKey {
        switch self {
        case .inbox: "What waits for you, from every project"
        case .chats: "Conversations outside projects"
        case .agents: "Model, instructions, tools and limits of each agent"
        case .tools: "Built-in and MCP tools, and what they may do"
        }
    }

    /// When the section starts working, by docs/ROADMAP.md.
    var arrives: LocalizedStringKey {
        switch self {
        case .inbox: "Arrives with projects."
        case .tools: "Arrives with MCP support."
        case .chats, .agents: "Arrives with the first full interface."
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .chats: "bubble.left.and.bubble.right"
        case .agents: "person.2"
        case .tools: "wrench.and.screwdriver"
        }
    }
}

/// What the sidebar has selected: a section, or a project.
enum SidebarSelection: Hashable {
    case section(SidebarItem)
    case project(Project.ID)
}

struct MainWindow: View {
    let askPanel: AskPanelController
    let projects: ProjectList
    @State private var selection: SidebarSelection = .section(.inbox)
    @State private var showsSidebar = true
    @State private var showsNewProject = false
    @State private var editedProject: Project?

    var body: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                Sidebar(selection: $selection, projects: projects, newProject: { showsNewProject = true }, editProject: { editedProject = $0 })
                    .frame(width: 232)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(8)
                    // The panel floats from the window's top edge and holds the window buttons, as macOS 26 sidebars do.
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            detail
        }
        .navigationTitle(title)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.snappy) { showsSidebar.toggle() }
                } label: {
                    Label("Sidebar", systemImage: "sidebar.left")
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .help("Show or hide the sidebar (⌃⌘S)")
            }
            ToolbarSpacer(.flexible)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    askPanel.show()
                } label: {
                    Label {
                        Text("Ask")
                    } icon: {
                        Image(nsImage: StudioGlyph.menuBar)
                    }
                }
                .help("Ask AI Studio (⌃⌥Space)")
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .containerBackground(for: .window) { StudioBackdrop() }
        #if DEBUG
        // `-StudioShowNewProject YES` (or `setup`) opens the New Project window at launch, for screenshots.
        .onAppear { if UserDefaults.standard.string(forKey: "StudioShowNewProject") != nil { showsNewProject = true } }
        // `-StudioEditProject YES` opens the first project's Edit Project window once projects have loaded.
        .task {
            guard UserDefaults.standard.bool(forKey: "StudioEditProject") else { return }
            try? await Task.sleep(for: .seconds(1))
            editedProject = projects.projects.first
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
        .onChange(of: projects.projects) {
            // A removed project's page has nothing left to show.
            if case .project(let id) = selection, projects.project(id) == nil {
                selection = .section(.inbox)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .section(let item):
            SectionView(item: item)
        case .project(let id):
            if let project = projects.project(id) {
                ProjectView(project: project, projects: projects) { editedProject = project }
            } else {
                SectionView(item: .inbox)
            }
        }
    }

    private var title: Text {
        switch selection {
        case .section(let item): Text(item.title)
        case .project(let id): Text(verbatim: projects.project(id)?.name ?? "")
        }
    }
}

/// The floating glass sidebar: room for the window buttons, the wordmark, the sections, projects and what runs now.
private struct Sidebar: View {
    @Binding var selection: SidebarSelection
    let projects: ProjectList
    let newProject: () -> Void
    let editProject: (Project) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 44)
            HStack(spacing: 10) {
                HaloMark().frame(width: 22, height: 22)
                // The product name, rounded like the letters of the ai-da mark.
                Text(verbatim: "AI Studio")
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                Spacer()
                Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            List(selection: Binding($selection)) {
                Section {
                    row(.inbox)
                }
                Section {
                    // Each project opens into its tasks once they exist (docs/ROADMAP.md, stage 3).
                    ForEach(projects.projects) { project in
                        Label(project.name, systemImage: project.environment.symbol)
                            .tag(SidebarSelection.project(project.id))
                            .contextMenu {
                                Button("Edit Project…") { editProject(project) }
                                if projects.localFolder(of: project) != nil {
                                    Button("Show in Finder") { projects.revealInFinder(project) }
                                }
                                Divider()
                                Button("Remove from AI Studio") { projects.remove(project) }
                            }
                    }
                    if let error = projects.errorMessage {
                        Text(verbatim: error)
                            .foregroundStyle(StudioColor.failure)
                            .selectionDisabled()
                    }
                    Button(action: newProject) {
                        Label("New Project", systemImage: "plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .selectionDisabled()
                    .help("A folder on this Mac or a git repository")
                } header: {
                    GroupLabel("Projects")
                }
                Section {
                    row(.chats)
                }
                Section {
                    ForEach(SidebarItem.setup) { row($0) }
                } header: {
                    GroupLabel("Setup")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            ActivityCard()
                .padding(10)
        }
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .tag(SidebarSelection.section(item))
    }
}

/// A sidebar group's name.
private struct GroupLabel: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// A section's page: a compact header bar with the title and its purpose, a hairline, then the content.
private struct SectionView: View {
    let item: SidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(item.title)
                    .font(.title3.weight(.semibold))
                Text(item.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Rectangle()
                .fill(StudioColor.hairline)
                .frame(height: 1)
            SectionPlaceholder(item: item)
        }
    }
}

/// A section that is not built yet: the mark at rest and when the section arrives.
private struct SectionPlaceholder: View {
    let item: SidebarItem

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 48, height: 48)
                .opacity(0.8)
            Text(item.arrives)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What runs in the background, at the foot of the sidebar.
private struct ActivityCard: View {
    var body: some View {
        // Stage 5 (docs/ROADMAP.md) lists running agents here, each with a step bar, and the day's cost.
        HStack(spacing: 8) {
            Circle()
                .fill(.tertiary)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("No agents running")
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.hairline))
    }
}
