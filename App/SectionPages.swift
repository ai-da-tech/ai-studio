import AgentKit
import BuiltinTools
import Store
import StudioArt
import SwiftUI

/// A section's page: a bar with its title and what it is for, then its content.
struct SectionPage<Content: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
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
                note("An agent without a model of its own uses the one chosen in Settings → Model. A cheap model is enough for @review.")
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

// MARK: Tools

/// What agents can do: the built-in tools with their risk, and `@lead`'s task tools.
struct ToolsPage: View {
    private let builtIn = BuiltinTools.all().map(\.spec)

    /// `@lead`'s tools, described here: their real specs name the project's agents.
    private let leadTools: [(name: String, risk: ToolRisk, summary: LocalizedStringKey)] = [
        ("list_tasks", .read, "Lists the goal’s tasks, their status and agents."),
        ("create_task", .write, "Adds a task to the goal, and can give it to an agent at once."),
        ("hand_off", .write, "Gives a task with its history to another agent, with a note."),
        ("set_status", .write, "Marks a task done, waiting or queued."),
    ]

    var body: some View {
        SectionPage(title: "Tools", subtitle: "Built-in and MCP tools, and what they may do") {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ToolGroup(title: "Built-in") {
                        ForEach(builtIn, id: \.name) { spec in
                            ToolRow(name: spec.name, risk: spec.risk, alwaysAsks: spec.alwaysAsks) {
                                Text(verbatim: spec.description)
                            }
                        }
                    }
                    ToolGroup(title: "@lead") {
                        ForEach(leadTools, id: \.name) { tool in
                            ToolRow(name: tool.name, risk: tool.risk, alwaysAsks: false) {
                                Text(tool.summary)
                            }
                        }
                    }
                    note("Reading runs on its own. Writing and reaching outside ask first, until you allow a tool for an agent; the shell and screenshots ask every time. MCP servers’ tools join with stage 2.")
                }
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(20)
            }
        }
    }
}

private struct ToolGroup<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding(.bottom, 8)
            VStack(spacing: 0) { content() }
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct ToolRow<Summary: View>: View {
    let name: String
    let risk: ToolRisk
    let alwaysAsks: Bool
    @ViewBuilder let summary: () -> Summary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name)
                .font(.callout.monospaced().weight(.medium))
                .frame(width: 150, alignment: .leading)
            summary()
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if alwaysAsks {
                Text("always asks")
                    .font(.caption)
                    .foregroundStyle(StudioColor.waiting)
            }
            RiskPill(risk: risk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.leading, 14) }
    }
}

private struct RiskPill: View {
    let risk: ToolRisk

    var body: some View {
        Text(verbatim: risk.rawValue)
            .font(.caption.monospaced())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .frame(width: 76, alignment: .trailing)
    }

    private var color: Color {
        switch risk {
        case .read: StudioColor.success
        case .write: StudioColor.waiting
        case .external: StudioColor.failure
        }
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

/// An agent's provider and model, here on its card: the common ones from Settings → Model, or its own.
struct AgentModelPicker: View {
    let agentID: String
    @AppStorage private var providerID: String
    @AppStorage private var model: String
    // Follows the common choice while the agent has none of its own.
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue

    init(agentID: String) {
        self.agentID = agentID
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(agentID))
        _model = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(agentID))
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
            if let provider {
                if provider != .onDevice {
                    TextField("Model", text: $model, prompt: Text(verbatim: ProviderSettings.model(for: provider)))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(maxWidth: 240)
                }
                if provider.needsKey, ((try? provider.keychain.read()) ?? nil)?.isEmpty != false {
                    Text("Add an API key for \(provider.title) in Settings → Model.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
        }
    }
}
