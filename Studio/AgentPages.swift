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
struct AgentsPage: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces

    var body: some View {
        SectionPage(title: "Agents", subtitle: "Model, instructions, tools and limits of each agent") {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)], alignment: .center, spacing: 12) {
                    ForEach(AgentProfile.builtIn) { agent in
                        AgentCard(agent: agent, projects: projects, workspaces: workspaces)
                    }
                }
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
                .padding(20)
                note("An agent without a model of its own uses the one chosen in Settings → Providers. A cheap model is enough for @review.")
                    .padding(.horizontal, 20)
                ExternalAgentsSection()
                    .frame(maxWidth: 980)
                    .frame(maxWidth: .infinity)
                    .padding(20)
            }
        }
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: agent.id, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "@\(agent.id)")
                        .font(.headline)
                        .foregroundStyle(AgentLook.color(agent.id))
                    Text(AgentsSection.summary(agent.id))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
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
            .font(.callout)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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

    private var provider: ProviderKind? { ProviderKind(rawValue: providerID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Provider", selection: $providerID) {
                Text("As in Settings: \(ProviderSettings.provider.title) · \(ProviderSettings.model(for: ProviderSettings.provider))").tag("")
                Divider()
                ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            .id(commonProviderID)
            // With a provider of its own, the model it asks there comes next, laid out as the effort under it.
            if let provider, provider != .onDevice {
                ModelField(provider: provider, model: $model)
            }
            EffortPicker(provider: provider ?? ProviderSettings.provider, effort: $effort)
            if let provider {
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
