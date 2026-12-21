import AgentKit
import Store
import StudioArt
import SwiftUI

/// The lead role and tool permissions are independent in custom teams.
struct AgentResponsibilities {
    let leads: Bool
    let tools: ProjectAgent.Tools
    var delegates: Bool { leads && tools == .all }

    init(_ agent: AgentProfile) {
        leads = agent.id == "lead"
        tools = AgentPolicy.standardTools(for: agent.id)
    }

    init(_ member: ProjectAgent) {
        leads = member.isCoordinator
        tools = member.tools
    }

    var badge: some View {
        let tint: Color = leads ? StudioColor.accent : tools == .all ? .secondary : .purple
        return Label {
            Text(leads ? LocalizedStringKey("Lead") : tools == .all ? "Read and write" : tools.title)
        } icon: {
            Image(systemName: leads ? "star.fill" : tools == .readOnly ? "eye" : tools == .none ? "text.bubble" : "wrench.and.screwdriver")
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.11), in: Capsule())
        .fixedSize()
    }

    var details: some View {
        Section {
            LabeledContent("Subtasks") {
                Text(delegates ? "Creates and assigns" : "Cannot create")
                    .foregroundStyle(delegates ? StudioColor.accent : .secondary)
            }
            LabeledContent("Kanban") { Text("You choose which subtasks appear").foregroundStyle(.secondary) }
        } header: {
            Text("Responsibilities")
        } footer: {
            if leads && !delegates {
                Text("The lead needs write tools to create and assign subtasks.")
            }
        }
    }
}

/// Edits the same per-agent instructions as Project Rules.
struct ProjectAgentInstructions: View {
    let handle: String
    @Binding var rules: ProjectRules
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Project instructions", text: Binding(
                    get: { rules.agents[handle] ?? "" },
                    set: { rules.agents[handle] = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                ), prompt: Text("What should this agent do and check in this project?"), axis: .vertical)
                .labelsHidden()
                .lineLimit(2...8)
                .textFieldStyle(.roundedBorder)
                InstructionFilesView(handle: handle, rules: $rules)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text("Project instructions").font(.caption.weight(.medium))
            if !expanded, let text = rules.agents[handle] ?? rules.instructionFiles[handle]?.first?.name, !text.isEmpty {
                Text(verbatim: text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct AgentAccessSection: View {
    let handle: String
    let leads: Bool
    var project: UUID?
    @State private var environment = ""

    var body: some View {
        Section {
            Picker("Project environment", selection: $environment) {
                Text("All environments").tag("")
                Text("This Mac").tag("local")
                Text("SSH").tag("ssh")
                Text("Sandbox").tag("sandbox")
            }
            ForEach(AgentAction.allCases, id: \.self) { action in
                if action != .delegation || leads {
                    let key = action.key(handle, project: project, environment: environment.isEmpty ? nil : environment)
                    AgentActionPicker(action: action, key: key).id(key)
                }
            }
        } header: {
            Text("Additional restrictions")
        } footer: {
            Text("The strictest shared, project and environment rule applies.")
            Text("Applies to calls checked by Studio, even in Auto. These settings cannot grant tools or control commands run independently by external programs.")
        }
    }
}

private struct AgentActionPicker: View {
    let action: AgentAction
    @AppStorage private var rule: AgentAction.Rule

    init(action: AgentAction, key: String) {
        self.action = action
        _rule = AppStorage(wrappedValue: .inherit, key)
    }

    private var title: LocalizedStringKey {
        switch action {
        case .delegation: "Subtasks"
        case .review: "MR and PR approvals"
        case .merge: "Merge and auto-merge (always confirm)"
        case .pipeline: "Retry or cancel CI"
        case .release: "Publish tags and releases"
        case .tracker: "Tracker updates"
        case .infrastructure: "Infrastructure"
        case .commands: "Shell commands"
        case .edits: "Other writes"
        case .external: "Other external actions"
        }
    }

    var body: some View {
        Picker(title, selection: $rule) {
            Text("Default").tag(AgentAction.Rule.inherit)
            Text("Ask each time").tag(AgentAction.Rule.ask)
            Text("Deny").tag(AgentAction.Rule.deny)
        }
    }
}
