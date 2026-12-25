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

    /// What the user's real home gives the agents that run under a home of their own, as links in it, made where the real
    /// one has it (the login and git's and ssh's settings, not the agents' own config): OpenCode's, Cursor's and Kiro's
    /// saved logins, `.gitconfig` and `.ssh`. A login the agent's program writes into the profile stays there, so a
    /// login done in a terminal, which writes to the real home, is the one it finds. Kiro's folders are made first, so
    /// a login done after the first start still lands where the link goes. A real Kiro folder an earlier run left in the
    /// profile is moved aside (or becomes the real home's, when that has none) so the link can be made.
    static let linkLogins = #"""
    link() { [ -e "$HOME/$1" ] || return 0; [ -e "$profile/$1" ] || [ -L "$profile/$1" ] && return 0; mkdir -p "$(dirname "$profile/$1")" && ln -s "$HOME/$1" "$profile/$1" 2>/dev/null; return 0; }
    for item in .gitconfig .ssh .config/git .local/share/opencode/auth.json .config/cursor/auth.json; do link "$item"; done
    case "$(uname -s)" in Darwin) kiro="Library/Application Support/kiro-cli";; *) kiro=".local/share/kiro-cli";; esac
    if [ -d "$profile/$kiro" ] && [ ! -L "$profile/$kiro" ]; then
      # A real folder from earlier runs: kept (moved aside, never deleted) so the link can take its place; with no
      # folder in the real home yet, it becomes the real one.
      if [ -e "$HOME/$kiro" ]; then mv "$profile/$kiro" "$profile/$kiro.old.$(date +%s).$$" 2>/dev/null
      else mkdir -p "$(dirname "$HOME/$kiro")" 2>/dev/null && mv "$profile/$kiro" "$HOME/$kiro" 2>/dev/null; fi
    fi
    mkdir -p "$HOME/$kiro" 2>/dev/null; link "$kiro"
    """#

    public static func launch(_ executable: String, agent: String, arguments: [String] = [], useOpenCodeJSON: Bool = false) -> String {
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
            let clearContent = agent == "opencode" && useOpenCodeJSON ? "" : "OPENCODE_CONFIG_CONTENT"
            let setup = #"""
            profile="$HOME/.ai-studio/profiles/\#(id)"
            mkdir -p -m 700 "$profile" || exit 1
            \#(linkLogins)
            unset OPENCODE_CONFIG \#(clearContent) OPENCODE_CONFIG_DIR CURSOR_CONFIG_DIR
            exec env HOME="$profile" XDG_CONFIG_HOME="$profile/.config" XDG_DATA_HOME="$profile/.local/share" XDG_STATE_HOME="$profile/.local/state" XDG_CACHE_HOME="$profile/.cache" OPENCODE_DISABLE_PROJECT_CONFIG=1
            """#
            return "/bin/sh -c " + CodexSession.quote(setup + " " + command)
        }
    }
}
