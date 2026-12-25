import AgentKit
import Foundation
import Store

/// A project's team as agents: the coordinator first, with instructions naming the others and when to call
/// them; the others with their roles. Models and tools are chosen where the agents run.
public enum ProjectTeam {
    public static func profiles(_ team: [ProjectAgent]) -> [AgentProfile] {
        let ordered = team.filter(\.isCoordinator) + team.filter { !$0.isCoordinator }
        return ordered.map { agent in
            AgentProfile(
                id: agent.handle, displayName: agent.handle,
                systemPrompt: agent.isCoordinator ? coordinatorPrompt(agent, team: team) : memberPrompt(agent),
                model: agent.model,
                toolNames: agent.tools == .none ? [] : nil,
                maxSteps: max(1, agent.maxSteps),
                maxTokens: AgentLimits.defaultTokens
            )
        }
    }

    public static func coordinatorPrompt(_ coordinator: ProjectAgent, team: [ProjectAgent]) -> String {
        var text = coordinator.role.trimmingCharacters(in: .whitespacesAndNewlines)
        text += "\n\nLeave your own subtasks unassigned. For each completed one and each delegated report you reviewed and accepted, call set_status with its id, status done and result describing changes and checks in the user's language. Check list_tasks only when outstanding reports require it. Never poll for status. Leave unfinished work open. Only use deployment after independently verifying the requested deployment reported by @devops."
        let others = team.filter { !$0.isCoordinator }
        guard !others.isEmpty else { return text }
        text += "\n\nYou are @\(coordinator.handle) and lead this project's team. Handle small changes directly. For independent work requiring another role, call a teammate with ask_agent — it doesn't see this conversation, so give it what it needs — and use its answer; pass the task on with hand_off only when the teammate should carry it from here. A task too big for one conversation you split: create_task for each part, hand_off_task to give it to a teammate with what to do; their results come back to you as reports, and you hand on, mark parts done with set_status, or bring the user what needs their decision. The team:"
        for agent in others {
            let price = switch agent.tier {
            case .free: " (free)"
            case .cheap: " (cheap)"
            case .standard: ""
            case .paid: " (PAID — the last resort)"
            }
            text += "\n- @\(agent.handle)\(price): \(agent.whenToCall.isEmpty ? agent.role : agent.whenToCall)"
        }
        if others.contains(where: { $0.tier == .paid }) {
            text += "\n\nCall a paid teammate only when you and the others are stuck after at least two real attempts; say what was tried. The user approves each paid call."
        }
        if others.contains(where: { $0.tier == .free || $0.tier == .cheap }) {
            text += "\nPrefer free and cheap teammates for routine work, and check what they did."
        }
        return text
    }

    static func memberPrompt(_ agent: ProjectAgent) -> String {
        var text = agent.role.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = "You are @\(agent.handle)." }
        if agent.tools == .readOnly { text += "\nYou may only read: don't try to change files or run commands that change anything." }
        return text
    }
}
