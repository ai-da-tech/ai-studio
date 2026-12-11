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
            for task in workspaces.workspace(for: project).tasks where task.status == .waiting || task.status == .review {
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
                        group("Waiting for your answer", symbol: "hand.raised", items.filter { $0.task.status == .waiting })
                        group("To review", symbol: "eye", items.filter { $0.task.status == .review })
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
            if task.status == .review {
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

/// The agents AI Studio comes with: what each does, its model, tools and limits.
/// Every agent in one place: AI Studio's built-in ones, the members of each project's team, and the external agents —
/// each on a card with what it runs on, its mode, tools and limits, changed right there.
struct AgentsPage: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    /// Opens a project's settings, for the rest of its team.
    var editProject: (Project) -> Void = { _ in }
    @State private var shown: Shown = {
        #if DEBUG
        // `-StudioAgentsShown external`, for screenshots.
        if UserDefaults.standard.string(forKey: "StudioAgentsShown") == "external" { return .external }
        #endif
        return .all
    }()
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
            case .builtIn(let id) where StudioAgents.own.contains(where: { $0.id == id }): return picked
            case .member(let project, let member) where projects.project(project)?.team.contains(where: { $0.id == member }) == true: return picked
            default: break
            }
        }
        #if DEBUG
        // `-StudioAgent lead` opens with that built-in agent picked, for screenshots.
        if let id = UserDefaults.standard.string(forKey: "StudioAgent"), AgentProfile.builtIn.contains(where: { $0.id == id }) { return .builtIn(id) }
        #endif
        return AgentProfile.builtIn.first.map { .builtIn($0.id) }
    }

    enum Shown: Hashable, CaseIterable {
        case all, builtIn, teams, external
    }

    private var builtIn: [AgentProfile] {
        StudioAgents.own.filter { matches($0.id, AgentsSection.modelSummary($0.id)) }
    }

    private var teams: [(project: Project, members: [ProjectAgent])] {
        projects.projects.filter { !$0.team.isEmpty }.compactMap { project in
            let members = project.team.filter { matches($0.handle, $0.whenToCall + " " + project.name) }
            return members.isEmpty ? nil : (project, members)
        }
    }

    private func matches(_ handle: String, _ words: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "@", with: "")
        return query.isEmpty || handle.lowercased().contains(query) || words.lowercased().contains(query)
    }

    private func count(_ kind: Shown) -> Int {
        switch kind {
        case .all: count(.builtIn) + count(.teams) + count(.external)
        case .builtIn: StudioAgents.own.count
        case .teams: projects.projects.reduce(0) { $0 + $1.team.count }
        case .external: CLIAgent.allCases.count + ExternalAgents.shared.added.count
        }
    }

    private func title(_ kind: Shown) -> LocalizedStringKey {
        switch kind {
        case .all: "All \(count(.all))"
        case .builtIn: "Built-in \(count(.builtIn))"
        case .teams: "Project Teams \(count(.teams))"
        case .external: "External \(count(.external))"
        }
    }

    private func shows(_ kind: Shown) -> Bool { shown == .all || shown == kind }

    var body: some View {
        let _ = CustomAgents.shared.agents
        return SectionPage(title: "Agents", subtitle: "Who works on tasks: their models, modes, tools and limits") {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Picker("Show", selection: $shown) {
                        ForEach(Shown.allCases, id: \.self) { Text(title($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    TextField("Find an agent", text: $search, prompt: Text("Find an agent"))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if shows(.builtIn) { builtInSection }
                            if shows(.teams) { teamsSection }
                            if shows(.external), search.isEmpty { ExternalAgentsSection() }
                        }
                        .pageWidth(.reading)
                        .padding(20)
                    }
                    // The chosen agent's settings, beside the list as every page's panel is.
                    if shown != .external, let pick = shownPick {
                        Rectangle().fill(StudioColor.hairline).frame(width: 1)
                        inspector(pick)
                            .frame(width: 320)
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
                if shown != .all { shown = .builtIn }
            }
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
                AgentsHeading(title: "Built-in", detail: "AI Studio’s own agents and yours, in every chat and in the projects that pick them. One without a model of its own uses the one chosen in Settings → Providers; a cheap model is enough for @review.")
                Spacer(minLength: 16)
                Button {
                    making = CustomAgentDraft(agent: CustomAgent(), original: nil)
                } label: {
                    Label("New Agent…", systemImage: "plus")
                }
                .help("Make an agent of your own: its handle, what it does, its instructions and tools")
                PresetMenu(projects: projects, workspaces: workspaces)
            }
            if builtIn.isEmpty {
                note("No built-in agent matches.")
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

/// Sets every built-in agent's engine in one click — Quality, Balanced, Economy — for every project or for one, with
/// a check by the preset in use and the way back to Settings.
private struct PresetMenu: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces

    /// What each agent would run on under the preset, from where it runs now.
    private func engines(_ preset: AgentPreset, in project: Project?) -> [String: AgentEngine] {
        Dictionary(uniqueKeysWithValues: AgentProfile.builtIn.map { agent in
            let now = project.map { workspaces.workspace(for: $0).policy(for: agent) } ?? AgentPolicy.standard(agent)
            return (agent.id, preset.engine(for: agent.id, provider: now.provider.rawValue, model: now.model, efforts: now.provider.efforts))
        })
    }

    private func current(in project: Project?) -> [String: AgentEngine] {
        if let project { return project.engines }
        return Dictionary(uniqueKeysWithValues: AgentProfile.builtIn.map { ($0.id, ProviderSettings.agentEngine($0.id)) })
    }

    private func isInUse(_ preset: AgentPreset, in project: Project?) -> Bool {
        let wanted = engines(preset, in: project)
        let now = current(in: project)
        return AgentProfile.builtIn.allSatisfy { now[$0.id] == wanted[$0.id] }
    }

    private func apply(_ preset: AgentPreset?, in project: Project?) {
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

    @ViewBuilder private func items(in project: Project?) -> some View {
        ForEach(AgentPreset.allCases) { preset in
            Toggle(isOn: Binding(get: { isInUse(preset, in: project) }, set: { if $0 { apply(preset, in: project) } })) {
                Text(preset.title)
                Text(preset.summary)
            }
        }
        Divider()
        Button(project == nil ? "Back to Settings for All" : "Back to the Agents’ Own") { apply(nil, in: project) }
    }

    var body: some View {
        Menu {
            Section("Everywhere") { items(in: nil) }
            if !projects.projects.isEmpty {
                Section("Only in a Project") {
                    ForEach(projects.projects) { project in
                        Menu(project.name) { items(in: project) }
                    }
                }
            }
        } label: {
            Label("Preset", systemImage: "slider.horizontal.below.square.and.square.filled")
        }
        .fixedSize()
        .help("Set every built-in agent’s model and effort at once: strong where thinking pays, cheap for routine")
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

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: handle, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(verbatim: "@\(handle)").font(.body.weight(.semibold))
                        badge
                    }
                    summary.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: engine).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Label { Text(mode.title) } icon: { Image(systemName: mode.symbol) }
                        .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
                // As wide as what it runs on, never cut: the description gives way first.
                .fixedSize(horizontal: true, vertical: false)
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

    /// The provider, its model unless it is the provider's own default, and the effort where it takes one; Apple's
    /// model on this Mac is the only one there and takes none.
    private static func words(_ kind: ProviderKind, model: String, effort: String) -> String {
        guard kind != .onDevice else { return kind.title }
        let model = model.isEmpty ? ProviderSettings.model(for: kind) : model
        let effort = kind.efforts.isEmpty ? "" : effort.isEmpty ? ProviderSettings.effort(for: kind) ?? "" : effort
        return [kind.title, model == "default" ? "" : model, effort].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "As @dev: Claude · opus" where the built-in agent of the member's handle has an engine of its own.
    static func inherited(_ handle: String) -> String? {
        let own = ProviderSettings.agentEngine(handle)
        guard let provider = ProviderKind(rawValue: own.provider) else { return nil }
        return String(localized: "As @\(handle): \(provider.title) · \(own.model.isEmpty ? ProviderSettings.model(for: provider) : own.model)")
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
            if isMade {
                Text("Yours").font(.caption2).foregroundStyle(.secondary)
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
            if member.isCoordinator {
                Label("Lead", systemImage: "star.fill").labelStyle(.iconOnly).font(.caption).foregroundStyle(StudioColor.accent)
                    .help("The project's lead")
            }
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
        if CustomAgents.readsOnly(agent.id) { return Text("Every reading tool, MCP servers’ included; nothing that changes") }
        switch agent.id {
        case "architect": return Text("Every reading tool, MCP servers’ included; nothing that changes")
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
                    LabeledContent("Steps") { Text(verbatim: "\(agent.maxSteps)").monospacedDigit().foregroundStyle(.secondary) }
                    LabeledContent("Tokens per answer") { Text(verbatim: agent.maxTokens.formatted()).monospacedDigit().foregroundStyle(.secondary) }
                }
                if let edit, let delete {
                    Section {
                        HStack {
                            Button("Edit…", action: edit)
                            Spacer()
                            Button("Delete…", role: .destructive) { deleting = true }
                        }
                    } footer: {
                        Text("Its handle, what it does, its instructions, tools and steps.")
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
            var changed = member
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
                               inherited: AgentEngineText.inherited(member.handle))
                }
                Section("Works") {
                    MemberModePicker(handle: member.handle, mode: bind(\.mode))
                    Picker("Tools", selection: bind(\.tools)) {
                        ForEach(ProjectAgent.Tools.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Price", selection: bind(\.tier)) {
                        ForEach(ProjectAgent.Tier.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                    }
                    LabeledContent("Steps") { Text(verbatim: "\(member.maxSteps)").monospacedDigit().foregroundStyle(.secondary) }
                    if member.tier == .paid {
                        LabeledContent("Calls a day") { Text(verbatim: "\(member.dailyLimit)").monospacedDigit().foregroundStyle(.secondary) }
                    }
                }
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

/// What an agent runs on as a form's rows: the provider, then its model and effort, each "As in Settings" until chosen.
struct EngineRows: View {
    @Binding var provider: String
    @Binding var model: String
    @Binding var effort: String
    /// What nothing chosen runs on, when it isn't Settings': a team member takes the built-in agent's of its handle.
    var inherited: String?

    private var kind: ProviderKind? { ProviderKind(rawValue: provider) }

    /// Another provider starts from its own model and effort: one named for the last would be asked of the wrong
    /// provider (OpenAI asked for `claude-opus-5-5`).
    private var providerChoice: Binding<String> {
        Binding {
            provider
        } set: { chosen in
            guard chosen != provider else { return }
            provider = chosen
            model = ""
            effort = ""
        }
    }

    var body: some View {
        Picker("Provider", selection: providerChoice) {
            if let inherited {
                Text(verbatim: inherited).tag("")
            } else {
                Text("As in Settings: \(ProviderSettings.provider.title)").tag("")
            }
            Divider()
            ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
        }
        if let kind, kind != .onDevice {
            ModelField(provider: kind, model: $model, labeled: true)
        }
        EffortPicker(provider: kind ?? ProviderSettings.provider, effort: $effort, labeled: true)
        if let kind, kind.needsKey, kind.keychain.isSavedForView == false {
            Text("Add an API key for \(kind.title) in Settings → Providers.")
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
    /// The provider's model in Settings, watched so "As in Settings" follows a change made there.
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
        if labeled, provider != .onDevice, !models.models(of: provider).isEmpty, !typing {
            // The form's own row, as Effort's: a long "As in Settings: …" is shortened there, where beside a
            // separate label it was moved under it.
            picker(models.models(of: provider), labeled: true)
                .help("The model it asks at this provider; As in Settings takes the provider's model from Settings → Providers")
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
            if provider == .onDevice {
                // Apple's model on this Mac is the only one there.
                Text(verbatim: provider.defaultModel).foregroundStyle(.secondary)
            } else if list.isEmpty || typing {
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
        .help("The model it asks at this provider; As in Settings takes the provider's model from Settings → Providers")
        .task(id: provider) { if provider.isReady { models.load([provider]) } }
    }

    /// A model not on the list is typed: its menu's last item, not a button beside it.
    private func picker(_ list: [ModelChoice], labeled: Bool) -> some View {
        Picker("Model", selection: Binding(get: { model }, set: { if $0 == Self.typeOwn { typing = true } else { model = $0 } })) {
            Text("As in Settings: \(settingsChoice)").tag("")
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
                    Text("As in Settings: \(common)").tag("")
                } else {
                    Text("As in Settings").tag("")
                }
                Divider()
                ForEach(provider.efforts, id: \.self) { Text(verbatim: $0).tag($0) }
                if !effort.isEmpty, !provider.efforts.contains(effort) { Text(verbatim: effort).tag(effort) }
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

/// Makes an agent of the user's own, or changes one: its handle, what it does, its instructions, tools and steps.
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
        if agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "Say what it does and how.") }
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
                }
                Section {
                    Picker("Tools", selection: $agent.readOnly) {
                        Text("All tools").tag(false)
                        Text("Only reading").tag(true)
                    }
                    Stepper(value: $agent.maxSteps, in: 5...100, step: 5) {
                        LabeledContent("Steps") { Text(verbatim: "\(agent.maxSteps)").monospacedDigit() }
                    }
                } footer: {
                    Text("Its model, effort and mode are set on its row, as the built-in agents’ are.")
                }
            }
            .formStyle(.grouped)
            if let problem, !agent.id.isEmpty {
                Text(verbatim: problem).font(.callout).foregroundStyle(StudioColor.failure).padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.original == nil ? "Create" : "Save") {
                    var made = agent
                    made.id = handle
                    made.summary = made.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    save(made)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
            .padding(20)
        }
        .frame(width: 520)
    }
}
