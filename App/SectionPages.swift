import AgentKit
import BuiltinTools
import Store
import StudioArt
import SwiftUI

/// A section's page: a bar with its title and what it is for — and, at its end, the page's own controls such as its
/// panels' toggles — then its content.
struct SectionPage<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory

    init(title: LocalizedStringKey, subtitle: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
        self.accessory = accessory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                accessory()
            }
            .padding(.horizontal, 20)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

extension SectionPage where Accessory == EmptyView {
    init(title: LocalizedStringKey, subtitle: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, content: content) { EmptyView() }
    }
}

/// Shows or hides a page's side panel, the same everywhere: the panel's side as the symbol, the accent while it
/// shows, and ⌥⌘0. The panel's state is the caller's, kept between launches.
struct PanelToggle: View {
    enum Side { case leading, trailing }
    let side: Side
    @Binding var shown: Bool
    /// What the panel holds, for the tooltip: "the details", "the calls"…
    let help: LocalizedStringKey

    var body: some View {
        Button {
            withAnimation(.snappy) { shown.toggle() }
        } label: {
            Image(systemName: side == .leading ? "sidebar.left" : "sidebar.right")
                .foregroundStyle(shown ? StudioColor.accent : .secondary)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut("0", modifiers: [.command, .option])
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: Inbox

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
    var body: some View {
        SectionPage(title: "Agents", subtitle: "Model, instructions, tools and limits of each agent") {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)], alignment: .center, spacing: 12) {
                    ForEach(AgentProfile.builtIn) { agent in
                        AgentCard(agent: agent)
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

/// A page with nothing to show yet: the mark, what it is for and how things get here.
struct EmptyPage: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                HStack(spacing: 6) {
                    Text("Name").foregroundStyle(.secondary)
                    TextField("Model", text: $model, prompt: Text(verbatim: ProviderSettings.model(for: provider)))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .labelsHidden()
                        .frame(maxWidth: 220)
                        .help("The model it asks at this provider; empty takes the provider's own from Settings")
                }
            }
            EffortPicker(provider: provider ?? ProviderSettings.provider, effort: $effort)
            if let provider {
                if provider.needsKey, ((try? provider.keychain.read()) ?? nil)?.isEmpty != false {
                    Text("Add an API key for \(provider.title) in Settings → Providers.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
        }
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
            .fixedSize()
            .help("How hard the agent's model thinks before it answers")
    }
}

private extension View {
    @ViewBuilder func labelsHidden(_ hidden: Bool) -> some View {
        if hidden { labelsHidden() } else { self }
    }
}
