import Store
import StudioArt
import SwiftUI

/// A task's side panel (docs/DESIGN.md): who took part — the agents that answered on it, were handed it or spent on
/// it as subagents, with their turns and tokens, the one that has it now first — then what the task spent.
struct TaskPanel: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @State private var ratesAnswers = false

    /// One agent's part in the task.
    struct Part: Identifiable, Equatable {
        let agentID: String
        var turns = 0
        /// Tokens without those read back from the prompt cache: what the agent's work cost anew.
        var tokens = 0
        /// Tokens read back from the prompt cache, at about a tenth of the price.
        var cached = 0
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
        for item in spend {
            parts[item.agentID, default: Part(agentID: item.agentID)].tokens += item.tokens - item.cachedTokens
            parts[item.agentID]?.cached += item.cachedTokens
        }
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
                    Button("Rate answers", systemImage: "checkmark.bubble") { ratesAnswers = true }
                        .buttonStyle(.link)
                        .sheet(isPresented: $ratesAnswers) { AnswerFeedbackSheet(task: task, workspace: workspace) }
                    TaskReviews(workspace: workspace, task: task)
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
                if !workspace.totalSpend(of: task.id).isEmpty {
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
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AgentLook.color(part.agentID).opacity(0.15), in: Capsule())
                    }
                }
                // Its answers in the conversation — not the model calls under them, which the spend below counts — and
                // its tokens without the cache's, which only cost a tenth (an audit, 2026-12-16: "Turns 12" beside
                // "79 model turns", and 5.1M of which 4.9M from the cache, read as the same kind of number).
                Group {
                    if part.turns > 0 {
                        Text("Answers: \(part.turns)")
                    } else if part.tokens > 0 {
                        Text("As a helper")
                    } else {
                        Text("No answer yet")
                    }
                    if part.tokens > 0, part.cached > 0 {
                        Text("\(shortTokens(part.tokens)) tokens, +\(shortTokens(part.cached)) from the cache")
                    } else if part.tokens > 0 {
                        Text("\(shortTokens(part.tokens)) tokens")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                if let last = part.last {
                    Text(last, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
