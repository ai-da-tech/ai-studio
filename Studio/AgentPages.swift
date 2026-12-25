import AgentClients
import AgentKit
import BuiltinTools
import Store
import StudioArt
import SwiftUI

/// What waits for the user across every project: tasks waiting for an answer, then results to look at.
struct InboxView: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let open: (Project, ProjectTask) -> Void

    private var items: [(project: Project, task: ProjectTask)] {
        var result: [(project: Project, task: ProjectTask)] = []
        for project in projects.projects {
            // The user's turn: an agent finished or asks; a task in review the user has seen already.
            for task in workspaces.workspace(for: project).tasks where task.status == .waiting {
                result.append((project, task))
            }
        }
        return result.sorted(by: Self.comesFirst)
    }

    /// Waiting before review, newest first within each — by when a task was made, so a row doesn't jump as its
    /// agent writes.
    private static func comesFirst(_ a: (project: Project, task: ProjectTask), _ b: (project: Project, task: ProjectTask)) -> Bool {
        let aWaits = a.task.status == .waiting
        let bWaits = b.task.status == .waiting
        if aWaits != bWaits { return aWaits }
        if a.task.createdAt != b.task.createdAt { return a.task.createdAt > b.task.createdAt }
        return a.task.id.uuidString < b.task.id.uuidString
    }

    var body: some View {
        SectionPage(title: "Inbox", subtitle: "What waits for you, from every project") {
            if items.isEmpty {
                EmptyPage(symbol: "tray", title: "Nothing waits for you", message: "Tasks show up here when an agent needs an answer or has a result for you to look at.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        group("Waiting for You", symbol: "hand.raised", items)
                    }
                    .pageWidth(.reading)
                    .padding(20)
                }
            }
        }
    }
}

extension InboxView {
    @ViewBuilder fileprivate func group(_ title: LocalizedStringKey, symbol: String, _ items: [(project: Project, task: ProjectTask)]) -> some View {
        if !items.isEmpty {
            Label { Text(title) } icon: { Image(systemName: symbol) }
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            ForEach(items, id: \.task.id) { item in
                InboxRow(project: item.project, task: item.task, open: { open(item.project, item.task) }) {
                    workspaces.workspace(for: item.project).setStatus(.done, of: item.task)
                }
            }
        }
    }
}

private struct InboxRow: View {
    let project: Project
    let task: ProjectTask
    let open: () -> Void
    let markDone: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            if let assignee = task.assignee {
                AgentAvatar(agentID: assignee, size: 28)
            } else {
                Image(systemName: "checklist").frame(width: 28)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: task.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: project.name)
                    if let assignee = task.assignee { Text(verbatim: "· @\(assignee)") }
                    Text(verbatim: "·")
                    Text(task.updatedAt, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                StatusDot(status: task.status)
                Text(task.status.title)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(task.status.color.opacity(0.14), in: Capsule())
            if task.status == .waiting {
                Button(action: markDone) { Image(systemName: "checkmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Mark done")
                    .accessibilityLabel("Mark done")
            }
        }
        .padding(12)
        .background(.quaternary.opacity(hovering ? 0.5 : 0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: open)
    }
}

// MARK: Agents

/// Every role in one place: AI Studio's built-in agents and the user's, and the members of each project's team — each
/// with what it runs on, its mode, tools and limits, changed in the panel beside the list. The coding agents that
/// bring their own engine (Claude Code, Codex, ACP) are on Providers, presets and team templates on Rules, Skills &
/// Templates (the user, 2026-12-13).
struct AgentsPage: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    /// Opens a project's settings, for the rest of its team.
    var editProject: (Project) -> Void = { _ in }
    @State private var search = ""
    /// The agent whose settings the panel on the right shows; the first built-in one until another is picked.
    @State private var picked: AgentPick?
    /// The agent being made (a blank one) or changed, in its sheet.
    @State private var making: CustomAgentDraft?

    /// A built-in agent by its handle, or a member of a project's team.
    enum AgentPick: Hashable {
        case builtIn(String)
        case member(project: Project.ID, member: UUID)
    }

    private var shownPick: AgentPick? {
        if let picked {
            switch picked {
            case .builtIn(let id) where builtIn.contains(where: { $0.id == id }): return picked
            case .member(let project, let member) where teams.contains(where: { team in
                team.project.id == project && team.members.contains { $0.id == member }
            }): return picked
            default: break
            }
        }
        #if DEBUG
        // `-StudioAgent lead` opens with that built-in agent picked, for screenshots.
        if let id = UserDefaults.standard.string(forKey: "StudioAgent"), builtIn.contains(where: { $0.id == id }) { return .builtIn(id) }
        #endif
        if let agent = builtIn.first { return .builtIn(agent.id) }
        guard let team = teams.first, let member = team.members.first else { return nil }
        return .member(project: team.project.id, member: member.id)
    }

    private var builtIn: [AgentProfile] {
        StudioAgents.own.filter { matches($0.id, AgentsSection.summary($0.id) + " " + AgentsSection.modelSummary($0.id)) }
    }

    private var teams: [(project: Project, members: [ProjectAgent])] {
        projects.projects.filter { !$0.team.isEmpty }.compactMap { project in
            let members = project.team.filter { matches($0.handle, $0.role + " " + $0.whenToCall + " " + project.name) }
            return members.isEmpty ? nil : (project, members)
        }
    }

    private func matches(_ handle: String, _ words: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "@", with: "")
        return query.isEmpty || handle.lowercased().contains(query) || words.lowercased().contains(query)
    }

    var body: some View {
        let _ = CustomAgents.shared.agents
        return SectionPage(title: "Agents", subtitle: "Who works on tasks: their models, modes, tools and limits") {
            VStack(spacing: 0) {
                // No tabs: All, Built-in and Project Teams showed the same list while no project had a team (the user,
                // 2026-12-13). Both kinds are sections of one page; the search finds in both.
                HStack(spacing: 12) {
                    Button("Coding Agents", systemImage: "slider.horizontal.3") {
                        UserDefaults.standard.set(ProvidersPage.Part.coding.rawValue, forKey: "providers.part")
                        NotificationCenter.default.post(name: SidebarItem.openNotification, object: SidebarItem.providers.rawValue)
                    }
                    Spacer()
                    TextField("Find an agent", text: $search, prompt: Text("Find an agent"))
                        .onChange(of: search) { picked = nil }
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                GeometryReader { bounds in
                    if bounds.size.width < 720, picked != nil, let pick = shownPick {
                        VStack(alignment: .leading, spacing: 0) {
                            Button("Back", systemImage: "chevron.left") { picked = nil }
                                .buttonStyle(.glass)
                                .padding(.horizontal, 16)
                                .padding(.top, 8)
                            inspector(pick)
                        }
                    } else if bounds.size.width >= 720, let pick = shownPick {
                        RememberedSplit(storageKey: "AgentInspector", minLeading: 390, minTrailing: 320, panel: .trailing) {
                            agentList
                        } trailing: {
                            inspector(pick)
                        }
                    } else {
                        agentList
                    }
                }
            }
        }
        #if DEBUG
        // `-StudioNewAgent YES` opens the New Agent sheet, for screenshots.
        .onAppear { if UserDefaults.standard.bool(forKey: "StudioNewAgent") { making = CustomAgentDraft(agent: CustomAgent(id: "writer", summary: "Writes the release notes", instructions: "Write the release notes for the changes merged since the last tag, grouped by what users notice."), original: nil) } }
        #endif
        .sheet(item: $making) { draft in
            CustomAgentSheet(draft: draft) { agent in
                CustomAgents.shared.save(agent, replacing: draft.original)
                picked = .builtIn(agent.id)
            }
        }
    }

    private var agentList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                builtInSection
                teamsSection
            }
            .pageWidth(.reading)
            .padding(20)
        }
    }

    @ViewBuilder private func inspector(_ pick: AgentPick) -> some View {
        switch pick {
        case .builtIn(let id):
            if let agent = StudioAgents.own.first(where: { $0.id == id }) {
                BuiltInAgentInspector(agent: agent, projects: projects, workspaces: workspaces,
                                      edit: CustomAgents.shared.agent(id).map { made in { making = CustomAgentDraft(agent: made, original: made.id) } },
                                      delete: CustomAgents.shared.agent(id) == nil ? nil : {
                                          CustomAgents.shared.remove(id)
                                          picked = nil
                                      })
                .id(id)
            }
        case .member(let projectID, let memberID):
            if let project = projects.project(projectID), let member = project.team.first(where: { $0.id == memberID }) {
                TeamMemberInspector(member: member, project: project, workspace: workspaces.workspace(for: project)) { editProject(project) }
                    .id(memberID)
            }
        }
    }

    @ViewBuilder private var builtInSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                AgentsHeading(title: "Shared Agents", detail: "AI Studio’s own agents and yours, in every chat and in the projects that pick them. One without a model of its own uses the default one on Providers; a cheap model is enough for @review.")
                Spacer(minLength: 16)
                Button {
                    making = CustomAgentDraft(agent: CustomAgent(), original: nil)
                } label: {
                    Label("New Agent…", systemImage: "plus")
                }
                .help("Make an agent of your own: its handle, what it does, its instructions and tools")
            }
            if builtIn.isEmpty {
                note("No shared agent matches.")
            }
            if !builtIn.isEmpty {
                AgentList {
                    ForEach(builtIn) { agent in
                        BuiltInAgentRow(agent: agent, isPicked: shownPick == .builtIn(agent.id), isMade: CustomAgents.shared.agent(agent.id) != nil) { picked = .builtIn(agent.id) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var teamsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            AgentsHeading(title: "Project Teams", detail: "A project's own agents. Its lead holds every task's conversation, plans first, and calls the others by what “When to call” says or gives them parts of a big task; paid ones only when stuck, each call approved.")
            if teams.isEmpty {
                note(search.isEmpty ? "No project has a team yet: Edit Project → Agents → Use a Team." : "No team member matches.")
            }
            ForEach(teams, id: \.project.id) { team in
                HStack(spacing: 8) {
                    Label(team.project.name, systemImage: team.project.environment.symbol)
                        .font(.headline)
                    Spacer()
                    Button("Edit Team…") { editProject(team.project) }
                        .controlSize(.small)
                }
                .padding(.top, 4)
                AgentList {
                    ForEach(team.members) { member in
                        let pick = AgentPick.member(project: team.project.id, member: member.id)
                        TeamMemberRow(member: member, isPicked: shownPick == pick) { picked = pick }
                    }
                }
            }
        }
    }
}

/// Sets every built-in agent's engine in one go — Quality, Balanced, Economy — for every project or for one, and tells
/// which preset is in use where. Library → Templates offers them.
@MainActor
struct PresetUse {
    let workspaces: TaskWorkspaces

    /// What each agent would run on under the preset, from where it runs now.
    func engines(_ preset: AgentPreset, in project: Project?) -> [String: AgentEngine] {
        Dictionary(uniqueKeysWithValues: AgentProfile.builtIn.map { agent in
            let now = project.map { workspaces.workspace(for: $0).policy(for: agent) } ?? AgentPolicy.standard(agent)
            return (agent.id, preset.engine(for: agent.id, provider: now.provider.rawValue, model: now.model, efforts: now.provider.efforts))
        })
    }

    private func current(in project: Project?) -> [String: AgentEngine] {
        if let project { return project.engines }
        return Dictionary(uniqueKeysWithValues: AgentProfile.builtIn.map { ($0.id, ProviderSettings.agentEngine($0.id)) })
    }

    func isInUse(_ preset: AgentPreset, in project: Project?) -> Bool {
        let wanted = engines(preset, in: project)
        let now = current(in: project)
        return AgentProfile.builtIn.allSatisfy { now[$0.id] == wanted[$0.id] }
    }

    /// Nil takes every agent back to Settings' engine, or a project back to the agents' own.
    func apply(_ preset: AgentPreset?, in project: Project?) {
        let chosen = preset.map { engines($0, in: project) } ?? [:]
        if let project {
            workspaces.workspace(for: project).setEngines(chosen)
            return
        }
        let defaults = UserDefaults.standard
        for agent in AgentProfile.builtIn {
            let engine = chosen[agent.id] ?? AgentEngine()
            defaults.set(engine.provider, forKey: ProviderSettings.agentProviderKey(agent.id))
            defaults.set(engine.model, forKey: ProviderSettings.agentModelKey(agent.id))
            defaults.set(engine.effort, forKey: ProviderSettings.agentEffortKey(agent.id))
        }
    }
}

extension AgentPreset {
    var title: LocalizedStringKey {
        switch self {
        case .quality: "Quality"
        case .balanced: "Balanced"
        case .economy: "Economy"
        }
    }

    var summary: LocalizedStringKey {
        switch self {
        case .quality: "The strongest model and a high effort for every agent"
        case .balanced: "Strong for code, plans and leading; cheap for reviews and small jobs"
        case .economy: "Cheap models and low efforts; a strong model only for @architect"
        }
    }
}

/// A group's title on the Agents page, and what it is in a sentence.
private struct AgentsHeading: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Agents as one grouped list: a row each, hairlines between them.
struct AgentList<Rows: View>: View {
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: rows) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.leading, 52) }
                    row
                }
            }
        }
        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioColor.hairline))
    }
}

/// An agent in the list: its avatar, handle and what it does, then what it runs on and the mode it starts in. The
/// picked one is lit; its settings are in the panel on the right.
struct AgentRow<Badge: View>: View {
    let handle: String
    let summary: Text
    let engine: String
    let mode: AgentMode
    let isPicked: Bool
    let pick: () -> Void
    @ViewBuilder var badge: Badge

    private var agentName: some View {
        Text(verbatim: "@\(handle)")
            .font(.body.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .layoutPriority(1)
    }

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: handle, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { agentName; badge }
                        VStack(alignment: .leading, spacing: 2) { agentName; badge }
                    }
                    summary.font(.callout).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: engine).font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing).truncationMode(.middle)
                    Label { Text(mode.title) } icon: { Image(systemName: mode.symbol) }
                        .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
                .frame(maxWidth: 260, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(isPicked ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: engine))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// What an agent runs on, in a few words: its own provider, model and effort, or the ones it takes over.
enum AgentEngineText {
    static func summary(provider: String, model: String, effort: String, inherited: String? = nil) -> String {
        if let kind = ProviderKind(rawValue: provider) { return words(kind, model: model, effort: effort) }
        if let inherited { return inherited }
        return words(ProviderSettings.provider, model: "", effort: effort)
    }

    /// The provider, its model unless it is the provider's own default, and the effort where it takes one.
    private static func words(_ kind: ProviderKind, model: String, effort: String) -> String {
        let model = model.isEmpty ? ProviderSettings.model(for: kind) : model
        let effort = kind.efforts.isEmpty ? "" : effort.isEmpty ? ProviderSettings.effort(for: kind) ?? "" : effort
        return [kind.title, model == "default" ? "" : modelName(model), effort].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// A model as the pickers name it — "Opus 5.5" for claude-opus-5-5, "Opus · newest" for opus — so the list says
    /// what the agent's panel says (the user, 2026-12-13: "claude-opus-5-5" on some rows, "opus" on others).
    static func modelName(_ model: String) -> String {
        SubscriptionBackend.claudeModels.first { $0.id == model }?.name ?? model
    }

    /// "As @dev: Claude · opus" where the built-in agent of the member's handle has an engine of its own.
    static func inherited(_ handle: String) -> String? {
        let own = ProviderSettings.agentEngine(handle)
        guard let provider = ProviderKind(rawValue: own.provider) else { return nil }
        return String(localized: "As @\(handle): \(provider.title) · \(modelName(own.model.isEmpty ? ProviderSettings.model(for: provider) : own.model))")
    }
}

/// A built-in agent's row, following its engine and mode as they change.
private struct BuiltInAgentRow: View {
    let agent: AgentProfile
    let isPicked: Bool
    let pick: () -> Void
    @AppStorage private var providerID: String
    @AppStorage private var model: String
    @AppStorage private var effort: String
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue

    var isMade = false

    init(agent: AgentProfile, isPicked: Bool, isMade: Bool = false, pick: @escaping () -> Void) {
        self.agent = agent
        self.isPicked = isPicked
        self.isMade = isMade
        self.pick = pick
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(agent.id))
        _model = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(agent.id))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(agent.id))
    }

    var body: some View {
        AgentRow(handle: agent.id, summary: Text(AgentsSection.summary(agent.id)),
                 engine: AgentEngineText.summary(provider: providerID, model: model, effort: effort),
                 mode: AgentModes.shared.mode(for: agent.id), isPicked: isPicked, pick: pick) {
            AgentResponsibilities(agent).badge
            if isMade {
                Text("Yours").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        }
            .id(commonProviderID)
    }
}

/// A project team's member in the list.
private struct TeamMemberRow: View {
    let member: ProjectAgent
    let isPicked: Bool
    let pick: () -> Void

    var body: some View {
        AgentRow(handle: member.handle,
                 summary: member.isCoordinator ? Text("Leads the project: plans first, calls the others and hands out parts of big tasks") : Text(verbatim: member.whenToCall),
                 engine: AgentEngineText.summary(provider: member.provider, model: member.model, effort: member.effort ?? "",
                                                 inherited: AgentEngineText.inherited(member.handle)),
                 mode: member.mode.flatMap(AgentMode.init(rawValue:)) ?? AgentModes.shared.mode(for: member.handle),
                 isPicked: isPicked, pick: pick) {
            AgentResponsibilities(member).badge
        }
    }
}

/// The head of the settings panel: who the agent is.
private struct InspectorHead: View {
    let handle: String
    let summary: Text

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgentAvatar(agentID: handle, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "@\(handle)").font(.headline)
                summary.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }
}

/// A built-in agent's settings: what it runs on, the mode it starts in, its tools and limits.
private struct BuiltInAgentInspector: View {
    let agent: AgentProfile
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    /// For an agent the user made: change it, or delete it.
    var edit: (() -> Void)?
    var delete: (() -> Void)?
    @State private var deleting = false
    @AppStorage private var providerID: String
    @AppStorage private var model: String
    @AppStorage private var effort: String
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue

    init(agent: AgentProfile, projects: ProjectList, workspaces: TaskWorkspaces, edit: (() -> Void)? = nil, delete: (() -> Void)? = nil) {
        self.agent = agent
        self.projects = projects
        self.workspaces = workspaces
        self.edit = edit
        self.delete = delete
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(agent.id))
        _model = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(agent.id))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(agent.id))
    }

    /// Projects that run the agent on an engine of their own, over the one set here.
    private var overrides: [(project: Project, engine: AgentEngine)] {
        projects.projects.compactMap { project in project.engines[agent.id].map { (project, $0) } }
    }

    private var tools: Text {
        if let names = agent.toolNames { return Text(verbatim: names.isEmpty ? "—" : names.joined(separator: ", ")) }
        if AgentResponsibilities(agent).tools == .readOnly { return Text("Every reading tool, MCP servers’ included; nothing that changes") }
        switch agent.id {
        case "devops": return Text("All tools, the project’s MCP servers (such as Kubernetes) included")
        default: return Text("All built-in tools")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            InspectorHead(handle: agent.id, summary: Text(AgentsSection.summary(agent.id)))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section("Runs on") {
                    EngineRows(provider: $providerID, model: $model, effort: $effort)
                        .id(commonProviderID)
                    if (ProviderKind(rawValue: providerID.isEmpty ? commonProviderID : providerID)) == .claudeSubscription {
                        UltracodeToggle(agentID: agent.id)
                    }
                    ForEach(overrides, id: \.project.id) { item in
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(verbatim: AgentCard.describe(item.engine)).lineLimit(1).foregroundStyle(.secondary)
                                Button("Reset") { workspaces.workspace(for: item.project).setEngine(nil, for: agent.id) }
                                    .buttonStyle(.link)
                                    .help("The project runs @\(agent.id) on the model set here again")
                            }
                        } label: {
                            Label(item.project.name, systemImage: "folder")
                        }
                    }
                }
                Section("Works") {
                    AgentModePicker(agentID: agent.id, labeled: true)
                    LabeledContent("Tools") { tools.foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                    AgentOwnLimitRows(agentID: agent.id)
                }
                AgentResponsibilities(agent).details
                AgentAccessSection(handle: agent.id, leads: agent.id == "lead")
                AgentBackupSection(handle: agent.id)
                if let edit, let delete {
                    Section {
                        HStack {
                            Button("Edit…", action: edit)
                            Spacer()
                            Button("Delete…", role: .destructive) { deleting = true }
                        }
                    } footer: {
                        Text("Its handle, what it does, its instructions and tools.")
                    }
                    .confirmationDialog("Delete @\(agent.id)?", isPresented: $deleting) {
                        Button("Delete", role: .destructive, action: delete)
                    } message: {
                        Text("Chats and projects stop offering it; what it did stays in their history.")
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// A team member's settings, changed here as in Edit Project → Agents, saved with the project.
private struct TeamMemberInspector: View {
    let member: ProjectAgent
    let project: Project
    let workspace: TaskWorkspace
    let editTeam: () -> Void

    private func bind<Value>(_ path: WritableKeyPath<ProjectAgent, Value>) -> Binding<Value> {
        Binding(get: { member[keyPath: path] }, set: { value in
            guard var changed = workspace.project.team.first(where: { $0.id == member.id }) else { return }
            changed[keyPath: path] = value
            workspace.changeTeamMember(changed)
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            InspectorHead(handle: member.handle,
                          summary: member.isCoordinator ? Text("Leads the project: plans first, calls the others and hands out parts of big tasks") : Text(verbatim: member.whenToCall))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section("Runs on") {
                    EngineRows(provider: bind(\.provider), model: bind(\.model),
                               effort: Binding(get: { member.effort ?? "" }, set: { bind(\.effort).wrappedValue = $0.isEmpty ? nil : $0 }),
                               inheritedHandle: member.handle)
                    if UltracodeToggle.runsOnClaudeCode(provider: member.provider, handle: member.handle) {
                        UltracodeToggle(agentID: member.handle)
                    }
                }
                Section("Works") {
                    MemberModePicker(handle: member.handle, mode: bind(\.mode))
                    Picker("Tools", selection: bind(\.tools)) {
                        ForEach(ProjectAgent.Tools.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Price", selection: bind(\.tier)) {
                        ForEach(ProjectAgent.Tier.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                    }
                    AgentOwnLimitRows(agentID: member.handle)
                    if member.tier == .paid {
                        LabeledContent("Calls a day") { Text(verbatim: "\(member.dailyLimit)").monospacedDigit().foregroundStyle(.secondary) }
                    }
                }
                AgentResponsibilities(member).details
                AgentAccessSection(handle: member.handle, leads: member.isCoordinator, project: project.id)
                AgentBackupSection(handle: member.handle, project: project.id)
                Section {
                    Button("Edit Team…", action: editTeam)
                } footer: {
                    Text("A member of \(project.name)'s team.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// A team member's mode: the one its role suggests, or its own.
struct MemberModePicker: View {
    let handle: String
    @Binding var mode: String?

    var body: some View {
        Picker("Mode", selection: Binding(get: { mode ?? "" }, set: { mode = $0.isEmpty ? nil : $0 })) {
            Text("As for the Role: \(Text(AgentModes.shared.mode(for: handle).title))").tag("")
            Divider()
            ForEach(AgentMode.allCases) { mode in
                Label { Text(mode.title) } icon: { Image(systemName: mode.symbol) }.tag(mode.rawValue)
            }
        }
        .help("The mode its conversations start in; ⇧Tab under the message field changes it for one")
    }
}

enum AgentCard {
    /// An engine in a few words: its provider and model, its effort.
    static func describe(_ engine: AgentEngine) -> String {
        let provider = ProviderKind(rawValue: engine.provider)?.title
        return [provider, engine.model.isEmpty ? nil : engine.model, engine.effort.isEmpty ? nil : engine.effort]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The mode a role's conversations start in, as in Claude Code; ⇧Tab under the message field changes it for one.
struct AgentModePicker: View {
    let agentID: String
    /// With its label, as a form's row.
    var labeled = false
    private var modes: AgentModes { .shared }

    var body: some View {
        Picker("Mode", selection: Binding(get: { modes.mode(for: agentID) }, set: { modes.set($0 == AgentMode.suggested(for: agentID) ? nil : $0, for: agentID) })) {
            ForEach(AgentMode.allCases) { mode in
                Label { Text(mode.title) } icon: { Image(systemName: mode.symbol) }.tag(mode)
            }
        }
        .labelsHidden(!labeled)
        .fixedSize(horizontal: !labeled, vertical: false)
        .help(Text(modes.mode(for: agentID).summary))
    }
}

/// Claude Code's Ultracode for one agent, in its Runs on where it runs on Claude Code.
struct UltracodeToggle: View {
    @AppStorage private var on: Bool

    init(agentID: String) {
        _on = AppStorage(wrappedValue: false, ProviderSettings.ultracodeKey(agentID))
    }

    /// A team member with no provider of its own runs on the built-in agent's of its handle, else Settings'.
    static func runsOnClaudeCode(provider: String, handle: String) -> Bool {
        let chosen = provider.isEmpty ? UserDefaults.standard.string(forKey: ProviderSettings.agentProviderKey(handle)) ?? "" : provider
        return (ProviderKind(rawValue: chosen) ?? ProviderSettings.provider) == .claudeSubscription
    }

    var body: some View {
        Toggle("Ultracode", isOn: $on)
            .help("Claude plans a workflow of many subagents for each substantive task — more thorough, and many more tokens. Takes effect when the agent's session starts again; meant for Extra High effort.")
    }
}

/// What an agent runs on as a form's rows: the provider, then its model and effort, each "Default" until chosen.
struct EngineRows: View {
    @Binding var provider: String
    @Binding var model: String
    @Binding var effort: String
    var inheritedHandle: String?
    @State private var pendingProvider: String?

    private var kind: ProviderKind? { ProviderKind(rawValue: provider) }
    private var defaultProvider: ProviderKind {
        inheritedHandle.flatMap { ProviderSettings.ownProvider(for: $0) } ?? ProviderSettings.provider
    }

    // An explicit model belongs to a provider. Pin both when editing an inherited choice.
    private var modelChoice: Binding<String> {
        Binding {
            if kind == nil, let inheritedHandle {
                let inherited = ProviderSettings.agentEngine(inheritedHandle)
                return inherited.model.isEmpty ? model : inherited.model
            }
            return kind == nil ? "" : model
        } set: { chosen in
            if kind == nil { provider = defaultProvider.rawValue }
            model = chosen
        }
    }

    /// Another provider starts from its own model and effort: one named for the last would be asked of the wrong
    /// provider (OpenAI asked for `claude-opus-5-5`).
    private var providerChoice: Binding<String> {
        Binding {
            provider
        } set: { chosen in
            guard chosen != provider else { return }
            if model.isEmpty && effort.isEmpty {
                provider = chosen
            } else {
                pendingProvider = chosen
            }
        }
    }

    var body: some View {
        Picker("Provider", selection: providerChoice) {
            if let inheritedHandle, let inherited = AgentEngineText.inherited(inheritedHandle) {
                Text(verbatim: inherited).tag("")
            } else {
                Text("Default").tag("")
            }
            Divider()
            ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            if !provider.isEmpty, kind == nil { Text(verbatim: provider).tag(provider) }
        }
        .alert("Change provider and reset model and effort?", isPresented: Binding(
            get: { pendingProvider != nil }, set: { if !$0 { pendingProvider = nil } }
        ), presenting: pendingProvider) { chosen in
            Button("Change Provider", role: .destructive) {
                provider = chosen
                model = ""
                effort = ""
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The new provider will use its defaults. Cancel to keep the current settings.")
        }
        .help(Text("Default: \(defaultProvider.title)"))
        let effective = kind ?? defaultProvider
        ModelField(provider: effective, model: modelChoice, labeled: true)
            .id(effective)
        EffortPicker(provider: effective, effort: $effort, labeled: true)
        if let kind, kind.needsKey, kind.keychain.isSavedForView == false {
            Text("Add an API key for \(kind.title) in Agents → Providers.")
                .font(.caption)
                .foregroundStyle(StudioColor.waiting)
        }
    }
}

/// The model an agent asks at its provider: one of the provider's own list, or typed where there is no list or the
/// one wanted isn't on it. Empty takes the provider's model from Settings.
struct ModelField: View {
    let provider: ProviderKind
    @Binding var model: String
    /// With its label, as in a form; without, under the provider on an agent's card.
    var labeled = false
    @State private var typing = false
    private let models = ProviderModels.shared
    /// The provider's model in Settings, watched so "Default" follows a change made there.
    @AppStorage private var settingsModel: String

    init(provider: ProviderKind, model: Binding<String>, labeled: Bool = false) {
        self.provider = provider
        _model = model
        self.labeled = labeled
        _settingsModel = AppStorage(wrappedValue: "", ProviderSettings.modelKey(for: provider))
    }

    private var settingsChoice: String { settingsModel.isEmpty ? provider.defaultModel : settingsModel }
    /// The menu's item that turns the picker into a field.
    private static let typeOwn = "\u{1}type"

    var body: some View {
        if labeled, !models.models(of: provider).isEmpty, !typing {
            // The form's own row, as Effort's: a long "Default: …" is shortened there, where beside a
            // separate label it was moved under it.
            picker(models.models(of: provider), labeled: true)
                .help("The model it asks at this provider; Default takes the provider's default model from Agents → Providers")
                .task(id: provider) { if provider.isReady { models.load([provider]) } }
        } else if labeled {
            LabeledContent("Model") { control }
        } else {
            // On a card it sits under the provider, in the card's Model row.
            control
        }
    }

    private var control: some View {
        let list = models.models(of: provider)
        return HStack(spacing: 4) {
            if list.isEmpty || typing {
                TextField("Model", text: $model, prompt: Text(verbatim: settingsChoice))
                    .textFieldStyle(.roundedBorder)
                    .font(.code())
                    .labelsHidden()
                    .frame(maxWidth: 240)
            } else {
                picker(list, labeled: false)
            }
            if typing, !list.isEmpty {
                Button("Choose from the List", systemImage: "list.bullet") { typing = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .help("The model it asks at this provider; Default takes the provider's default model from Agents → Providers")
        .task(id: provider) { if provider.isReady { models.load([provider]) } }
    }

    /// A model not on the list is typed: its menu's last item, not a button beside it.
    private func picker(_ list: [ModelChoice], labeled: Bool) -> some View {
        Picker("Model", selection: Binding(get: { model }, set: { if $0 == Self.typeOwn { typing = true } else { model = $0 } })) {
            if provider.acpProgram != nil {
                Text("Program default").tag("")
            } else if settingsChoice == "default" {
                Text("Default").tag("")
            } else {
                Text("Default: \(settingsChoice)").tag("")
            }
            Divider()
            ForEach(list) { choice in Text(verbatim: choice.name ?? choice.id).tag(choice.id) }
            if !model.isEmpty, !list.contains(where: { $0.id == model }) { Text(verbatim: model).tag(model) }
            Divider()
            Text("Other Model ID…").tag(Self.typeOwn)
        }
        .labelsHidden(!labeled)
        .fixedSize(horizontal: !labeled, vertical: false)
    }
}

/// An agent's own effort: its provider's setting, or one of the efforts the provider takes. Nothing when it takes none.
struct EffortPicker: View {
    let provider: ProviderKind
    @Binding var effort: String
    /// With its label, as in a form; without, as on an agent's card.
    var labeled = false

    var body: some View {
        // The program's own levels arrive with the models it reported.
        let _ = ProviderModels.shared.models(of: provider)
        if !provider.efforts.isEmpty {
            if labeled { picker } else {
                HStack(spacing: 6) {
                    Text("Effort").foregroundStyle(.secondary)
                    picker
                }
            }
        }
    }

    private var picker: some View {
            Picker("Effort", selection: $effort) {
                if let common = ProviderSettings.effort(for: provider) {
                    Text("Default: \(common)").tag("")
                } else {
                    Text("Default").tag("")
                }
                Divider()
                ForEach(provider.efforts, id: \.self) { Text(verbatim: provider.effortName($0)).tag($0) }
                if !effort.isEmpty, !provider.efforts.contains(effort) { Text(verbatim: provider.effortName(effort)).tag(effort) }
            }
            .labelsHidden(!labeled)
            // In a form the row lays the picker out at its end, as the other rows' are.
            .fixedSize(horizontal: !labeled, vertical: false)
            .help("How hard the agent's model thinks before it answers")
    }
}

private extension View {
    @ViewBuilder func labelsHidden(_ hidden: Bool) -> some View {
        if hidden { labelsHidden() } else { self }
    }
}

/// An agent in its sheet: the one being changed, or a blank one being made.
struct CustomAgentDraft: Identifiable {
    var agent: CustomAgent
    /// The handle it had, when it is changed.
    let original: String?
    var id: String { original ?? "new" }
}

/// Makes an agent of the user's own, or changes one: its handle, what it does, its instructions, and tools.
private struct CustomAgentSheet: View {
    let draft: CustomAgentDraft
    let save: (CustomAgent) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var agent: CustomAgent

    init(draft: CustomAgentDraft, save: @escaping (CustomAgent) -> Void) {
        self.draft = draft
        self.save = save
        _agent = State(initialValue: draft.agent)
    }

    private var handle: String {
        agent.id.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "@", with: "").lowercased()
    }

    private var problem: String? {
        if let problem = CustomAgents.shared.problem(with: handle, original: draft.original) { return problem }
        if agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, agent.instructionFiles?.isEmpty != false { return String(localized: "Say what it does and how.") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.original == nil ? "New Agent" : "Edit @\(draft.original ?? "")")
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Handle", text: $agent.id, prompt: Text(verbatim: "designer"))
                    TextField("What it does", text: $agent.summary, prompt: Text("Writes the release notes"))
                } footer: {
                    Text("Called as @\(handle.isEmpty ? "handle" : handle) in chats and tasks; what it does is shown on its row and told to the other agents.")
                }
                Section("Instructions") {
                    TextEditor(text: $agent.instructions)
                        .font(.body)
                        .frame(minHeight: 140)
                        .scrollContentBackground(.hidden)
                    InstructionFilesView(files: Binding(get: { agent.instructionFiles ?? [] },
                                                        set: { agent.instructionFiles = $0.isEmpty ? nil : $0 }))
                }
                Section {
                    Picker("Tools", selection: $agent.readOnly) {
                        Text("All tools").tag(false)
                        Text("Only reading").tag(true)
                    }
                } footer: {
                    Text("Its model, effort, mode, steps and tokens are set on its row, as the built-in agents’ are.")
                }
            }
            .formStyle(.grouped)
            if let problem, !agent.id.isEmpty {
                Text(verbatim: problem).font(.callout).foregroundStyle(StudioColor.failure).padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(draft.original == nil ? "Create" : "Save") {
                    var made = agent
                    made.id = handle
                    made.summary = made.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    save(made)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
            .padding(20)
        }
        .frame(width: 520)
    }
}
