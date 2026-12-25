import Foundation

/// Tools the user allowed for a whole agent. Kept in user defaults until the Store module holds settings.
public enum AgentGrants {
    private static func key(_ agentID: String) -> String { "grants.\(agentID)" }

    public static func tools(for agentID: String, defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: key(agentID)) ?? [])
    }

    public static func allow(_ tool: String, for agentID: String, defaults: UserDefaults = .standard) {
        defaults.set(Array(tools(for: agentID, defaults: defaults).union([tool])).sorted(), forKey: key(agentID))
    }

    public static func revoke(_ tool: String, for agentID: String, defaults: UserDefaults = .standard) {
        defaults.set(Array(tools(for: agentID, defaults: defaults).subtracting([tool])).sorted(), forKey: key(agentID))
    }
}

public enum AgentPermissionPolicy {
    public enum Choice: Sendable { case once, forAgent, everything, deny }

    /// How much harm an ACP agent's kind of request can do: looking reads, editing writes, the rest reaches out.
    public static func risk(ofACPKind kind: String?) -> ToolRisk {
        switch kind {
        case "read", "search", "think": .read
        case "edit", "move", "delete": .write
        default: .external
        }
    }

    public static func restriction(_ rule: AgentAction.Rule, mode: AgentMode, call: ToolCall,
                                   spec: ToolSpec, unattended: Bool) -> AgentMode.Verdict? {
        guard rule != .inherit else { return nil }
        if case .refuse(let reason) = mode.verdict(for: call, spec: spec) { return .refuse(reason) }
        guard rule != .deny else { return .refuse("This action is blocked by the agent’s settings.") }
        if unattended {
            return .refuse("This action requires explicit approval in the agent’s settings. Report it as blocked for this unattended run.")
        }
        return .ask
    }

    public static func verdict(mode: AgentMode, call: ToolCall, spec: ToolSpec, granted: Bool,
                               evenIfAllowed: Bool = false) -> AgentMode.Verdict {
        if !evenIfAllowed || mode == .auto {
            let result = mode.verdict(for: call, spec: spec)
            if result != .ask { return result }
        }
        return spec.canBeGranted && granted ? .allow : .ask
    }

    public static func resolve(_ choice: Choice, spec: ToolSpec, requester: String,
                               defaults: UserDefaults = .standard) -> PermissionDecision {
        if choice == .deny { return .deny }
        if choice == .forAgent && spec.canBeGranted {
            AgentGrants.allow(spec.name, for: requester, defaults: defaults)
        }
        return .allow
    }
}
