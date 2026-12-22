import AgentKit
import Foundation

/// Claude Code reading files through Bash — `cat file`, `head -n 80 file`, `sed -n '1,80p' file` — instead of its
/// Read tool: more than half of an agent's calls on 2026-12-15, each another step that reads the whole conversation
/// again. A PreToolUse hook turns down exactly those commands — the whole command a plain read of named files, no
/// pipe, redirect, heredoc, substitution or glob — and tells Claude to use Read. `cat` in a heredoc for a commit
/// message, `npm test | tail -20` and `tail -n 50 build.log` go on as before.
///
/// The hook is POSIX `sh`, `sed` and `grep -E`, so it runs wherever Claude Code does: this Mac, an SSH host, a
/// sandbox. It always exits 0: a hook that fails must never stop Claude.
public enum ClaudeReadGuard {
    /// What Claude is told when a read is turned down.
    static let reason = "Read the file with the Read tool instead (offset and limit read a part of it): AI Studio turns plain file reads through Bash off, as each is another step. Pipes, redirects and tail are left alone."

    /// The hook's command line, given the JSON of the call on its standard input.
    public static let script: String = {
        let deny = #"{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"\#(reason)\"}}"#
        return #"i=$(cat); c=$(printf %s "$i" | sed -n "s/.*\"command\": *\"\([^\"]*\)\".*/\1/p" | head -n 1); "#
            + #"printf %s "$c" | grep -Eq "^(cat|head|sed -n [^ ]+)( +[^ |;&<>()\`\$\\*?{}]+)+ *$" || exit 0; "#
            + #"printf %s "\#(deny)"; exit 0"#
    }()

    /// Claude Code's `hooks` setting with the guard on Bash.
    public static var hooks: JSONValue {
        .object(["PreToolUse": .array([.object([
            "matcher": .string("Bash"),
            "hooks": .array([.object(["type": .string("command"), "command": .string(script)])]),
        ])])])
    }

    /// The `hooks` setting as JSON text, for `--settings`.
    public static var hooksJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(hooks)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// For an ACP session's `_meta`: Claude Code's adapter hands `extraArgs` to the program as flags, so the guard
    /// goes as `--settings`. Other agents ignore it.
    public static var acpOptions: [String: JSONValue] {
        ["strictMcpConfig": .bool(true), "settingSources": .array([]),
         "extraArgs": .object(["settings": .string(#"{"hooks":"# + hooksJSON + "}")])]
    }

    /// `_meta` for a session without AI Studio's tools.
    public static var acpMeta: JSONValue {
        .object(["claudeCode": .object(["options": .object(acpOptions)])])
    }
}
