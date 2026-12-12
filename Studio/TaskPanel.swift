import Store
import StudioArt
import SwiftUI

/// A task's side panel (docs/DESIGN.md): who took part — the agents that answered on it, were handed it or spent on
/// it as subagents, with their turns and tokens, the one that has it now first — then what the task spent.
struct TaskPanel: View {
    let task: ProjectTask
    let workspace: TaskWorkspace

    /// One agent's part in the task.
    struct Part: Identifiable, Equatable {
        let agentID: String
        var turns = 0
        var tokens = 0
        var last: Date?
        var id: String { agentID }
    }

    /// The task's agents: the one that has it first, then by when they last did something on it — those that only
    /// spent as subagents, or were handed it without a turn yet, after.
    static func parts(entries: [TaskEntry], spend: [AgentSpend], assignee: String?) -> [Part] {
        var parts: [String: Part] = [:]
        for entry in entries {
            switch entry.kind {
            case .turn(let agent, _, _, _, _, _):
                parts[agent, default: Part(agentID: agent)].turns += 1
                parts[agent]?.last = entry.at
            case .handOff(let from, let to, _):
                for agent in [from, to].compactMap(\.self) where parts[agent] == nil { parts[agent] = Part(agentID: agent) }
            default:
                break
            }
        }
        for item in spend { parts[item.agentID, default: Part(agentID: item.agentID)].tokens += item.tokens }
        if let assignee, parts[assignee] == nil { parts[assignee] = Part(agentID: assignee) }
        return parts.values.sorted { a, b in
            if (a.agentID == assignee) != (b.agentID == assignee) { return a.agentID == assignee }
            return (a.last ?? .distantPast, b.agentID) > (b.last ?? .distantPast, a.agentID)
        }
    }

    var body: some View {
        let spend = workspace.spend(of: task.id)
        let parts = Self.parts(entries: workspace.entries[task.id] ?? [], spend: spend, assignee: task.assignee)
        NavigatorPanel(title: "Task", symbol: "person.2") {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Who took part").font(.subheadline.weight(.semibold))
                    if parts.isEmpty {
                        Text("No agent has worked on it yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(parts) { part in
                        row(part, hasIt: part.agentID == task.assignee)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                if !spend.isEmpty {
                    Divider()
                    TaskSpendDetail(workspace: workspace, task: task, width: nil)
                        .padding(-4)
                }
            }
        }
    }

    private func row(_ part: Part, hasIt: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            AgentAvatar(agentID: part.agentID, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: "@" + part.agentID)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AgentLook.color(part.agentID))
                    if hasIt {
                        Text("Has the task")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AgentLook.color(part.agentID).opacity(0.15), in: Capsule())
                    }
                }
                Group {
                    if part.turns > 0, part.tokens > 0 {
                        Text("Turns: \(part.turns) · \(shortTokens(part.tokens)) tokens")
                    } else if part.turns > 0 {
                        Text("Turns: \(part.turns)")
                    } else if part.tokens > 0 {
                        Text("As a helper · \(shortTokens(part.tokens)) tokens")
                    } else {
                        Text("No turn yet")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                if let last = part.last {
                    Text(last, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
