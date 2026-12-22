import Foundation

/// Applied on the execution host, after locating the executable in the user's installation.
public enum AgentConfiguration {
    /// app-server has no --ignore-user-config. Keep login and resumable threads available
    /// without importing the user's config.toml, plugins, rules or MCP registrations.
    static let codexSetup = #"""
    original="${CODEX_HOME:-$HOME/.codex}"
    studio="$HOME/.ai-studio/profiles/codex"
    mkdir -p -m 700 "$studio" || exit 1
    if [ "$original" != "$studio" ]; then
      for item in auth.json sessions archived_sessions; do
        if [ -e "$original/$item" ] && [ ! -e "$studio/$item" ] && [ ! -L "$studio/$item" ]; then
          ln -s "$original/$item" "$studio/$item" 2>/dev/null || [ -e "$studio/$item" ] || exit 1
        fi
      done
    fi
    export CODEX_HOME="$studio"
    """#

    public static func launch(_ executable: String, agent: String, arguments: [String] = []) -> String {
        let command = ([executable] + arguments.map(CodexSession.quote)).joined(separator: " ")
        switch agent {
        case "codex", "codex-acp":
            return "/bin/sh -c " + CodexSession.quote(codexSetup + "\nexec " + command)
        case "claude", "claude-acp":
            // Claude's native settings switches are passed in both CLI and ACP sessions.
            return command
        default:
            // Expand the executable and PATH with the original HOME before switching profiles.
            let id = agent.utf8.map { String(format: "%02x", $0) }.joined()
            let setup = #"""
            profile="$HOME/.ai-studio/profiles/\#(id)"
            mkdir -p -m 700 "$profile" || exit 1
            unset OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_CONFIG_DIR GEMINI_CLI_HOME CURSOR_CONFIG_DIR
            exec env HOME="$profile" XDG_CONFIG_HOME="$profile/.config" XDG_DATA_HOME="$profile/.local/share" XDG_STATE_HOME="$profile/.local/state" XDG_CACHE_HOME="$profile/.cache" OPENCODE_DISABLE_PROJECT_CONFIG=1
            """#
            return "/bin/sh -c " + CodexSession.quote(setup + " " + command)
        }
    }
}
