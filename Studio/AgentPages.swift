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

    /// Waiting before review, newest first within each.
    private static func comesFirst(_ a: (project: Project, task: ProjectTask), _ b: (project: Project, task: ProjectTask)) -> Bool {
        let aWaits = a.task.status == .waiting
        let bWaits = b.task.status == .waiting
        if aWaits != bWaits { return aWaits }
        return a.task.updatedAt > b.task.updatedAt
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
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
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
    @State private var shown = Shown.all
    @State private var search = ""

    enum Shown: Hashable, CaseIterable {
        case all, builtIn, teams, external
    }

    private var builtIn: [AgentProfile] {
        AgentProfile.builtIn.filter { matches($0.id, AgentsSection.modelSummary($0.id)) }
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
        case .builtIn: AgentProfile.builtIn.count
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
        SectionPage(title: "Agents", subtitle: "Who works on tasks: their models, modes, tools and limits") {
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
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if shows(.builtIn) { builtInSection }
                        if shows(.teams) { teamsSection }
                        if shows(.external), search.isEmpty { ExternalAgentsSection() }
                    }
                    .frame(maxWidth: 980)
                    .frame(maxWidth: .infinity)
                    .padding(20)
                }
            }
        }
    }

    private var grid: [GridItem] { [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)] }

    @ViewBuilder private var builtInSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                AgentsHeading(title: "Built-in", detail: "AI Studio’s own agents, in every project and chat. One without a model of its own uses the one chosen in Settings → Providers; a cheap model is enough for @review.")
                Spacer(minLength: 16)
                PresetMenu(projects: projects, workspaces: workspaces)
            }
            if builtIn.isEmpty {
                note("No built-in agent matches.")
            }
            LazyVGrid(columns: grid, alignment: .leading, spacing: 12) {
                ForEach(builtIn) { agent in
                    AgentCard(agent: agent, projects: projects, workspaces: workspaces)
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
                LazyVGrid(columns: grid, alignment: .leading, spacing: 12) {
                    ForEach(team.members) { member in
                        TeamMemberCard(member: member, workspace: workspaces.workspace(for: team.project))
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

/// An agent's card: its avatar, handle and what it does, a badge, then its settings in rows.
struct AgentCardShell<Badge: View, Rows: View>: View {
    let handle: String
    let summary: Text
    @ViewBuilder var badge: Badge
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: handle, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(verbatim: "@\(handle)")
                            .font(.headline)
                            .foregroundStyle(AgentLook.color(handle))
                        badge
                    }
                    summary
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                rows
            }
            .font(.callout)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// A member of a project's team on the Agents page: changed here as in Edit Project → Agents, saved with the project.
struct TeamMemberCard: View {
    let member: ProjectAgent
    let workspace: TaskWorkspace

    private func bind<Value>(_ path: WritableKeyPath<ProjectAgent, Value>) -> Binding<Value> {
        Binding(get: { member[keyPath: path] }, set: { value in
            var changed = member
            changed[keyPath: path] = value
            workspace.changeTeamMember(changed)
        })
    }

    var body: some View {
        AgentCardShell(handle: member.handle,
                       summary: member.isCoordinator ? Text("Leads the project: plans first, calls the others and hands out parts of big tasks") : Text(verbatim: member.whenToCall)) {
            if member.isCoordinator {
                Label("Lead", systemImage: "star.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.accent)
            }
        } rows: {
            GridRow(alignment: .firstTextBaseline) {
                Text("Model").foregroundStyle(.secondary)
                EnginePicker(provider: bind(\.provider), model: bind(\.model),
                             effort: Binding(get: { member.effort ?? "" }, set: { bind(\.effort).wrappedValue = $0.isEmpty ? nil : $0 }),
                             inherited: Self.inherited(member.handle))
            }
            GridRow(alignment: .firstTextBaseline) {
                Text("Mode").foregroundStyle(.secondary)
                MemberModePicker(handle: member.handle, mode: bind(\.mode)).labelsHidden().fixedSize()
            }
            GridRow(alignment: .firstTextBaseline) {
                Text("Tools").foregroundStyle(.secondary)
                Picker("Tools", selection: bind(\.tools)) {
                    ForEach(ProjectAgent.Tools.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow(alignment: .firstTextBaseline) {
                Text("Price").foregroundStyle(.secondary)
                Picker("Price", selection: bind(\.tier)) {
                    ForEach(ProjectAgent.Tier.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                Text("Limits").foregroundStyle(.secondary)
                Text(member.tier == .paid ? "Steps: \(member.maxSteps) · At most \(member.dailyLimit) calls a day" : "Steps: \(member.maxSteps)")
            }
        }
    }
}

extension TeamMemberCard {
    /// "As @dev: Claude · opus" where the built-in agent of the member's handle has an engine of its own.
    static func inherited(_ handle: String) -> String? {
        let own = ProviderSettings.agentEngine(handle)
        guard let provider = ProviderKind(rawValue: own.provider) else { return nil }
        return String(localized: "As @\(handle): \(provider.title) · \(own.model.isEmpty ? ProviderSettings.model(for: provider) : own.model)")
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

private struct AgentCard: View {
    let agent: AgentProfile
    let projects: ProjectList
    let workspaces: TaskWorkspaces

    /// Projects that run the agent on an engine of their own, over the one set here.
    private var overrides: [(project: Project, engine: AgentEngine)] {
        projects.projects.compactMap { project in project.engines[agent.id].map { (project, $0) } }
    }

    var body: some View {
        AgentCardShell(handle: agent.id, summary: Text(AgentsSection.summary(agent.id))) {
            EmptyView()
        } rows: {
                GridRow(alignment: .firstTextBaseline) {
                    Text("Model").foregroundStyle(.secondary)
                    AgentModelPicker(agentID: agent.id)
                }
                if !overrides.isEmpty {
                    GridRow(alignment: .firstTextBaseline) {
                        Text("In projects").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(overrides, id: \.project.id) { item in
                                HStack(spacing: 6) {
                                    Image(systemName: "folder.fill").foregroundStyle(StudioColor.accent).font(.caption)
                                    Text(verbatim: "\(item.project.name): " + Self.describe(item.engine))
                                        .lineLimit(1)
                                    Button("Reset") { workspaces.workspace(for: item.project).setEngine(nil, for: agent.id) }
                                        .buttonStyle(.link)
                                        .font(.caption)
                                        .help("The project runs @\(agent.id) on the model set here again")
                                }
                            }
                        }
                    }
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Mode").foregroundStyle(.secondary)
                    AgentModePicker(agentID: agent.id)
                }
                GridRow {
                    Text("Tools").foregroundStyle(.secondary)
                    if let names = agent.toolNames {
                        Text(verbatim: names.isEmpty ? "—" : names.joined(separator: ", "))
                            .lineLimit(3)
                    } else if agent.id == "architect" {
                        Text("Every reading tool, MCP servers’ included; nothing that changes")
                    } else if agent.id == "devops" {
                        Text("All tools, the project’s MCP servers (such as Kubernetes) included")
                    } else {
                        Text("All built-in tools")
                    }
                }
                GridRow {
                    Text("Limits").foregroundStyle(.secondary)
                    Text("Steps: \(agent.maxSteps) · Tokens per answer: \(agent.maxTokens)")
                }
        }
    }
}

extension AgentCard {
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
    private var modes: AgentModes { .shared }

    var body: some View {
        Picker("Mode", selection: Binding(get: { modes.mode(for: agentID) }, set: { modes.set($0 == AgentMode.suggested(for: agentID) ? nil : $0, for: agentID) })) {
            ForEach(AgentMode.allCases) { mode in
                Label { Text(mode.title) } icon: { Image(systemName: mode.symbol) }.tag(mode)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help(Text(modes.mode(for: agentID).summary))
    }
}

/// An agent's provider and model, here on its card: the common ones from Settings → Providers, or its own.
struct AgentModelPicker: View {
    let agentID: String
    @AppStorage private var providerID: String
    @AppStorage private var model: String
    @AppStorage private var effort: String
    // Follows the common choice while the agent has none of its own.
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue

    init(agentID: String) {
        self.agentID = agentID
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(agentID))
        _model = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(agentID))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(agentID))
    }

    var body: some View {
        EnginePicker(provider: $providerID, model: $model, effort: $effort)
            .id(commonProviderID)
    }
}

/// A provider, its model and effort, as on an agent's card: Settings' where nothing is chosen.
struct EnginePicker: View {
    @Binding var provider: String
    @Binding var model: String
    @Binding var effort: String
    /// What nothing chosen runs on, when it isn't Settings': a team member takes the built-in agent's of its handle.
    var inherited: String?

    private var kind: ProviderKind? { ProviderKind(rawValue: provider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Provider", selection: $provider) {
                if let inherited {
                    Text(verbatim: inherited).tag("")
                } else {
                    Text("As in Settings: \(ProviderSettings.provider.title) · \(ProviderSettings.model(for: ProviderSettings.provider))").tag("")
                }
                Divider()
                ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            // With a provider of its own, the model it asks there comes next, laid out as the effort under it.
            if let provider = kind, provider != .onDevice {
                ModelField(provider: provider, model: $model)
            }
            EffortPicker(provider: kind ?? ProviderSettings.provider, effort: $effort)
            if let provider = kind {
                if provider.needsKey, provider.keychain.isSavedForView == false {
                    Text("Add an API key for \(provider.title) in Settings → Providers.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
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

    var body: some View {
        if labeled {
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
                    .font(.callout.monospaced())
                    .labelsHidden()
                    .frame(maxWidth: 240)
            } else {
                Picker("Model", selection: $model) {
                    Text("As in Settings: \(settingsChoice)").tag("")
                    Divider()
                    ForEach(list) { choice in Text(verbatim: choice.name ?? choice.id).tag(choice.id) }
                    if !model.isEmpty, !list.contains(where: { $0.id == model }) { Text(verbatim: model).tag(model) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if !list.isEmpty {
                Button(typing ? "Choose from the List" : "Type a Model ID", systemImage: typing ? "list.bullet" : "character.cursor.ibeam") {
                    typing.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
        .help("The model it asks at this provider; As in Settings takes the provider's model from Settings → Providers")
        .task(id: provider) { if provider.isReady { models.load([provider]) } }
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
