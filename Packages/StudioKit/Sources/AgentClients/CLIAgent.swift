import Environments
import Foundation

/// A coding agent's own command line, driven through its programmatic mode: no ACP adapter and nothing
/// installed by AI Studio. In a Docker Sandbox it comes with the agent's kit and acts freely inside it; on this
/// Mac or an SSH host it must already be there, and works read-only.
public enum CLIAgent: String, CaseIterable, Sendable, Identifiable {
    case claude, codex

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// The program on the host.
    public var program: String { rawValue }

    /// The sbx kit that comes with it.
    public var kit: String { rawValue }

    /// The sbx service whose secret logs it in inside sandboxes.
    public var service: String {
        switch self {
        case .claude: "anthropic"
        case .codex: "openai"
        }
    }

    /// Starts a session in `folder` on `host`. `freely`: it acts without asking, as only a sandbox allows.
    /// `claudeToken`: the placeholder of a Claude subscription token kept by sbx, set for Claude in a sandbox.
    public func session(on host: any ProjectHost, in folder: String, freely: Bool, claudeToken: String? = nil) throws -> any CodingAgentSession {
        switch self {
        case .claude:
            // Outside a sandbox the tools that need approval are refused, so Claude reads and answers.
            // Through `env`: hosts start a command with `exec`, which takes no assignments before it.
            let token = claudeToken.map { "env CLAUDE_CODE_OAUTH_TOKEN=\($0) " } ?? ""
            return try ClaudeCodeSession(launch: host.launch(token + ClaudeCodeSession.command(skipPermissions: freely), in: folder))
        case .codex:
            return CodexSession(host: host, folder: folder, skipApprovals: freely)
        }
    }
}
