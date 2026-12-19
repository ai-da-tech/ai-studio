import Store
import StudioArt
import SwiftUI

/// The Edit Project window: the project's name and repositories, where it runs, its agents and MCP servers.
struct ProjectSettingsSheet: View {
    let project: Project
    let projects: ProjectList
    let finish: () -> Void
    @State private var draft: ProjectDraft
    @State private var progress: String?
    @State private var errorMessage: String?
    @State private var part: Part? = .general
    #if !EDITOR_ONLY
    @State private var publishOnDone: Bool
    #endif

    /// The window's parts, listed on its left.
    enum Part: Hashable, CaseIterable, Identifiable {
        case general, environment, agents, rules, skills, mcp, sources, hooks, automations
        var id: Self { self }

        /// The editor's projects have no agents, servers, task sources or hooks.
        static var shown: [Part] {
            #if EDITOR_ONLY
            [.general, .environment]
            #else
            allCases
            #endif
        }

        var title: LocalizedStringKey {
            switch self {
            case .general: "General"
            case .environment: "Where It Runs"
            case .agents: "Agents"
            case .rules: "Rules"
            case .skills: "Skills"
            case .mcp: "MCP Servers"
            case .sources: "Task Sources"
            case .hooks: "Hooks"
            case .automations: "Automations"
            }
        }

        var symbol: String {
            switch self {
            case .general: "folder"
            case .environment: "desktopcomputer"
            case .agents: "person.2"
            case .rules: "list.bullet.clipboard"
            case .skills: "graduationcap"
            case .mcp: "puzzlepiece.extension"
            case .sources: "tray.and.arrow.down"
            case .hooks: "arrow.triangle.branch"
            case .automations: "clock.arrow.2.circlepath"
            }
        }
    }

    private var automationCount: Int {
        #if EDITOR_ONLY
        0
        #else
        (AppDelegate.current?.automations.automations.filter { $0.projectID == project.id }.count ?? 0)
            + (AppDelegate.current?.serverJobs.jobs(of: project.id).filter { !$0.isOver }.count ?? 0)
        #endif
    }

    /// How many there are, in the list: repositories, agents, servers, sources.
    private func badge(for part: Part) -> Int {
        switch part {
        // No number by General: it counted the repositories, which the name doesn't say (the check of 2026-12-14).
        case .general: 0
        case .environment: 0
        case .agents: draft.team.isEmpty ? draft.agentIDs.count : draft.team.count
        case .rules: draft.packs.count
        case .skills: draft.roleSkills.values.filter(\.isOverridden).count
        case .mcp: draft.mcpServers.count
        case .sources: draft.taskSources.count
        case .hooks: draft.hooks.count
        case .automations: automationCount
        }
    }

    init(project: Project, projects: ProjectList, finish: @escaping () -> Void) {
        self.project = project
        self.projects = projects
        self.finish = finish
        _draft = State(initialValue: ProjectDraft(project))
        #if !EDITOR_ONLY
        _publishOnDone = State(initialValue: PublishOnDone.isOn(for: project.id))
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if EDITOR_ONLY
            SheetHeader(title: "Edit Project", subtitle: "Its repositories and where it runs")
            #else
            SheetHeader(title: "Edit Project", subtitle: "Its repositories, where it runs, who works on it, which MCP servers they use and where tasks come from")
            #endif
            Divider()
            HStack(spacing: 0) {
                List(Part.shown, selection: $part) { item in
                    Label { Text(item.title) } icon: { Image(systemName: item.symbol) }
                        .badge(badge(for: item))
                        .tag(item)
                }
                .listStyle(.sidebar)
                .frame(width: 220)
                Divider()
                Form {
                    switch part ?? .general {
                    case .general:
                        Section {
                            TextField("Name", text: $draft.name)
                        }
                        RepositoriesSection(draft: draft, projects: projects)
                        #if !EDITOR_ONLY
                        Section {
                            Toggle("Offer a commit and pull request when a task is done", isOn: $publishOnDone)
                        } footer: {
                            Text("“Done” first shows the accepted changes, the branch and the pull request; nothing is pushed until you confirm.")
                        }
                        Section {
                            Toggle("Run tasks side by side, each in its own git worktree", isOn: $draft.worktrees)
                        } footer: {
                            Text("Each task gets its own working copy on its own branch before its first turn, where the project runs, so agents on different tasks don’t touch each other’s files or yours. It starts from the last commit: changes not committed in the main copy aren’t in it. Commit & Pull Request takes everything in it. A done task’s copy is removed unless something in it is left uncommitted.")
                        }
                        #endif
                    case .environment:
                        EnvironmentSection(draft: draft, projects: projects)
                    #if EDITOR_ONLY
                    default:
                        EmptyView()
                    #else
                    case .agents:
                        if draft.team.isEmpty { AgentsSection(draft: draft) }
                        TeamSection(draft: draft)
                    case .rules:
                        ProjectPacksSection(draft: draft)
                        ProjectRulesSection(draft: draft)
                    case .skills:
                        RoleSkillsSection(draft: draft, project: project)
                    case .mcp:
                        MCPSection(draft: draft, projectFolders: project.localFolders)
                    case .sources:
                        FoundIntegrationsSection(draft: draft)
                        TaskSourcesSection(draft: draft)
                    case .hooks:
                        HooksSection(draft: draft)
                    case .automations:
                        if let automations = AppDelegate.current?.automations, let jobs = AppDelegate.current?.serverJobs {
                            ProjectAutomationsSection(project: project, projects: projects, automations: automations)
                            ProjectServerJobsSection(project: project, projects: projects, jobs: jobs)
                        }
                    #endif
                    }
                }
                .formStyle(.grouped)
            }
            #if DEBUG
            // `-StudioEditSources YES` / `-StudioEditTeam YES` open those parts, for screenshots.
            .onAppear {
                if UserDefaults.standard.bool(forKey: "StudioEditSources") { part = .sources }
                if UserDefaults.standard.bool(forKey: "StudioEditTeam") { part = .agents }
                if UserDefaults.standard.bool(forKey: "StudioEditRules") { part = .rules }
                if UserDefaults.standard.bool(forKey: "StudioEditSkills") { part = .skills }
                // `-StudioEditHooks YES` opens Hooks, with a hook to show when the project has none.
                if UserDefaults.standard.bool(forKey: "StudioEditHooks") {
                    part = .hooks
                    if draft.hooks.isEmpty { draft.hooks = [ToolHook(event: .afterTool, tools: "write_file|edit_file", command: "swiftlint lint --quiet", timeout: 30)] }
                }
                if UserDefaults.standard.bool(forKey: "StudioEditAutomations") || DebugSheet.wants("projectAutomation") || DebugSheet.wants("serverJob") { part = .automations }
                // `-StudioSheet mcpCatalog|mcpServer` opens the MCP servers part with that sheet.
                if DebugSheet.wants("mcpCatalog") || DebugSheet.wants("mcpServer") { part = .mcp }
            }
            #endif
            Divider()
            HStack {
                if let message = errorMessage ?? projects.errorMessage {
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(3)
                }
                Spacer()
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel, action: finish)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 860, height: 720)
        .disabled(progress != nil)
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty && !draft.repositories.isEmpty
            && draft.projectEnvironment != nil && agentsChosen
    }

    /// AI Studio's projects need someone to work on them; the editor's have no agents.
    private var agentsChosen: Bool {
        #if EDITOR_ONLY
        true
        #else
        (!draft.agentIDs.isEmpty || !draft.team.isEmpty) && TeamSection.problem(draft.team) == nil
        #endif
    }

    private func save() async {
        guard let environment = draft.projectEnvironment else { return }
        errorMessage = nil
        progress = String(localized: "Saving…")
        defer { progress = nil }
        do {
            var edited = project
            edited.name = draft.name
            try draft.saveSSHPassword()
            edited.repositories = try await draft.checkedOutRepositories { progress = $0 }
            edited.environment = environment
            edited.agentIDs = draft.chosenAgentIDs
            edited.mcpServers = draft.mcpServers
            edited.taskSources = draft.taskSources
            edited.team = draft.team
            edited.rules = draft.rules
            edited.roleSkills = draft.roleSkills.filter { $0.value.isOverridden }
            edited.packs = draft.packs
            edited.worktrees = draft.worktrees
            edited.hooks = draft.hooks.filter { !$0.command.trimmingCharacters(in: .whitespaces).isEmpty }
            if projects.update(edited) {
                #if !EDITOR_ONLY
                PublishOnDone.set(publishOnDone, for: project.id)
                #endif
                finish()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
