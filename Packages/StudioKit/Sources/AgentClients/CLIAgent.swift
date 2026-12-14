import Environments
import Foundation

/// A coding agent's own command line, nothing installed by AI Studio: Claude Code and Codex through their
/// programmatic modes, GitHub Copilot, OpenCode, Kiro and Cursor through their own ACP mode. In a Docker Sandbox
/// it comes with the agent's sbx kit and acts freely inside it; on this Mac or an SSH host it must already be
/// there, and works read-only.
public enum CLIAgent: String, CaseIterable, Sendable, Identifiable {
    case claude, codex, copilot, opencode, kiro, cursor

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .copilot: "GitHub Copilot"
        case .opencode: "OpenCode"
        case .kiro: "Kiro"
        case .cursor: "Cursor"
        }
    }

    /// The program on the host.
    public var program: String {
        switch self {
        case .kiro: "kiro-cli"
        case .cursor: "cursor-agent"
        default: rawValue
        }
    }

    /// The command that starts it as an ACP server, for the agents driven that way; `freely` lets it act without
    /// asking where the agent has such a switch (permission requests are answered too).
    public func acpCommand(freely: Bool) -> String? {
        switch self {
        case .claude, .codex: nil
        case .copilot: freely ? "copilot --acp --allow-all" : "copilot --acp"
        case .opencode: "opencode acp"
        case .kiro: "kiro-cli acp"
        case .cursor: "cursor-agent acp"
        }
    }

    /// The sbx kit that comes with it.
    public var kit: String { rawValue }

    /// The sbx service whose secret logs it in inside sandboxes; nil for OpenCode, which uses the model
    /// providers' secrets sbx keeps, and Kiro, which logs in inside its sandbox.
    public var service: String? {
        switch self {
        case .claude: "anthropic"
        case .codex: "openai"
        case .copilot: "copilot"
        case .cursor: "cursor"
        case .opencode, .kiro: nil
        }
    }

    /// Starts a session in `folder` on `host`. `freely`: it acts without asking, as only a sandbox allows.
    /// `claudeToken`: the placeholder of a Claude subscription token kept by sbx, set for Claude in a sandbox.
    /// `model`, `effort`, `resume` and `ultracode` are Claude's (see `ClaudeCodeSession.command`).
    public func session(on host: any ProjectHost, in folder: String, freely: Bool, claudeToken: String? = nil,
                        model: String? = nil, effort: String? = nil, resume: String? = nil, ultracode: Bool = false,
                        tools: StudioToolsServer? = nil, subagentModel: String? = nil, compactWindow: Int? = nil) throws -> any CodingAgentSession {
        switch self {
        case .claude:
            // Outside a sandbox the tools that need approval are refused, so Claude reads and answers.
            // Through `env`: hosts start a command with `exec`, which takes no assignments before it.
            let token = "env " + ClaudeCodeSession.environment(token: claudeToken, subagentModel: subagentModel, compactWindow: compactWindow)
                .map { "\($0.key)=\(CodexSession.quote($0.value))" }.joined(separator: " ") + " "
            let command = ClaudeCodeSession.command(skipPermissions: freely, model: model, effort: effort, resume: resume,
                                                    ultracode: ultracode, tools: tools)
            return try ClaudeCodeSession(launch: host.launch(token + CLIAgent.claude.found(running: command), in: folder))
        case .codex:
            return CodexSession(host: host, folder: folder, skipApprovals: freely, tools: tools)
        case .copilot, .opencode, .kiro, .cursor:
            throw HostFailure("\(name) runs over ACP; start it with acpCommand.")
        }
    }
}
