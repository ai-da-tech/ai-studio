public enum PermissionDecision: Sendable, Equatable {
    case allow
    case deny
    /// Not run, for a reason the model is told — such as the plan mode, which only looks.
    case refuse(String)
}

/// Decides, before every tool call, whether it may run.
public protocol PermissionGate: Sendable {
    func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision
}

/// Runs tools up to `autoAllow` risk on its own and asks about the rest, and about every tool that always asks.
/// The default asks about nothing and denies everything above reading.
public struct RiskPolicy: PermissionGate {
    public let autoAllow: ToolRisk
    public let ask: @Sendable (ToolCall, ToolSpec) async -> PermissionDecision

    public init(
        autoAllow: ToolRisk = .read,
        ask: @escaping @Sendable (ToolCall, ToolSpec) async -> PermissionDecision = { _, _ in .deny }
    ) {
        self.autoAllow = autoAllow
        self.ask = ask
    }

    public func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision {
        spec.risk <= autoAllow && !spec.alwaysAsks ? .allow : await ask(call, spec)
    }
}

/// Commands around tool calls, after the gate let one through: `before` may stop it with a reason for the model;
/// `after` may add to its result.
public protocol ToolHooks: Sendable {
    func before(_ call: ToolCall) async -> String?
    func after(_ call: ToolCall, result: ToolResult) async -> ToolResult
}
