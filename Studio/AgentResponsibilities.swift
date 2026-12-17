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

    var body: some View {
        DisclosureGroup {
            TextField("Project instructions", text: Binding(
                get: { rules.agents[handle] ?? "" },
                set: { rules.agents[handle] = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ), prompt: Text("What should this agent do and check in this project?"), axis: .vertical)
            .labelsHidden()
            .lineLimit(2...8)
            .textFieldStyle(.roundedBorder)
            .padding(.top, 4)
        } label: {
            Text("Project instructions").font(.caption.weight(.medium))
            if let text = rules.agents[handle], !text.isEmpty {
                Text(verbatim: text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
