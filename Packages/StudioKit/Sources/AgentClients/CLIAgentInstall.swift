import Environments
import Foundation

/// Where an agent's program is and how it gets there: each vendor's own installer puts it in the user's folder —
/// no Node, no editor — and AI Studio keeps Claude Code and Codex with the agents it fetches. An editor's extension
/// that carries the program is looked in last.
extension CLIAgent {
    /// Where its installer, AI Studio or an editor puts it, as shell words, in the order they are tried.
    var copies: [String] {
        let local = #""$HOME"/.local/bin/\#(program)"#
        let editors = SubscriptionBackend.extensionFolders
        return switch self {
        // AI Studio's own copies first after the installers': the Claude Code that comes with its ACP adapter, and
        // Codex's release it runs as app-server — fetched by AI Studio, so nothing more to install.
        case .claude:
            [local, #""$HOME"/.claude/local/claude"#, #""$HOME"/.ai-studio/agents/claude-acp/*/claude"#]
                + editors.map { #""$HOME"/\#($0)/anthropic.claude-code-*/resources/native-binary/claude"# }
        case .codex:
            [local, #""$HOME"/.ai-studio/agents/codex/*/bin/codex"#, #""$HOME"/.ai-studio/agents/codex/*/codex-*-apple-darwin"#]
                + editors.map { #""$HOME"/\#($0)/openai.chatgpt-*/bin/macos-*/codex"# }
        case .opencode:
            [#""$HOME"/.opencode/bin/opencode"#, local]
        case .kiro, .cursor:
            [local]
        }
    }

    /// Sets `$program` to where it is — on the PATH, else the first of `copies` that is there, the newest version of
    /// it — or says it isn't there and fails.
    public var locate: String {
        let places = copies.map { #"ls -d \#($0) 2>/dev/null | sort -V | tail -n 1"# }.joined(separator: "; ")
        return #"program="$(command -v \#(program) 2>/dev/null || { \#(places); } | head -n 1)"; "#
            + #"[ -n "$program" ] || { echo "\#(program): command not found" >&2; exit 127; }"#
    }

    /// `command`, which starts with the program's name, run with the program `locate` finds. A host starts a
    /// command with `exec`, so this is one `sh -c`; the program's folder goes on PATH, for what it runs beside it.
    public func found(running command: String, isolated: Bool = false) -> String {
        let arguments = command.hasPrefix(program) ? String(command.dropFirst(program.count)) : " " + command
        let run = #""$program""# + arguments
        let start = isolated ? AgentConfiguration.launch(run, agent: id) : run
        return "/bin/sh -c " + Self.quote(locate + "; " + companions + #"export program PATH="$(dirname "$program"):$PATH"; exec "# + start)
    }

    /// Codex since 0.174 runs its tools — the shell, reading files — through `codex-code-mode-host` beside it. The
    /// package AI Studio installs has it; a bare binary from before, in a folder the user can write, gets it once,
    /// checked against its SHA-256. Without it an agent on Codex can't touch the repository.
    var companions: String {
        guard self == .codex else { return "" }
        let release = "https://github.com/openai/codex/releases/download/rust-v0.174.0"
        let hosts = [
            ("Darwin arm64", "aarch64-apple-darwin", "d4d09c74f279325169f886aff4d0e0640a2131ce23d6d473be8fc9ea5409f058"),
            ("Darwin x86_64", "x86_64-apple-darwin", "782174065dfcc0f995354207a3c2f164071754d9550f2ff83277bd9a01c9d7d6"),
            ("Linux aarch64", "aarch64-unknown-linux-musl", "3aa036ef5704bd69b6a879a2cd660269fb34419423773fbbe0fe491109b25198"),
            ("Linux arm64", "aarch64-unknown-linux-musl", "3aa036ef5704bd69b6a879a2cd660269fb34419423773fbbe0fe491109b25198"),
            ("Linux x86_64", "x86_64-unknown-linux-musl", "9cdd310f36f72e7cab61856a9e21820512235bd41923eab1f86cf73623d11e74"),
        ]
        let cases = hosts.map { uname, target, sha in
            "\"\(uname)\") url='\(release)/codex-code-mode-host-\(target).tar.gz'; sha='\(sha)'; file='codex-code-mode-host-\(target)';;"
        }.joined(separator: " ")
        return #"dir="$(dirname "$program")"; "#
            + #"if [ ! -x "$dir/codex-code-mode-host" ] && ! command -v codex-code-mode-host >/dev/null 2>&1 && [ -w "$dir" ]; then "#
            + #"case "$(uname -sm)" in \#(cases) *) url='';; esac; "#
            + #"if [ -n "$url" ]; then tmp="$(mktemp -d)" && curl -fsSL -o "$tmp/download" "$url" "#
            + #"&& echo "$sha  $tmp/download" | (sha256sum -c - 2>/dev/null || shasum -a 256 -c -) >/dev/null "#
            + #"&& tar -xzf "$tmp/download" -C "$tmp" && chmod +x "$tmp/$file" && mv -f "$tmp/$file" "$dir/codex-code-mode-host"; rm -rf "$tmp"; fi; fi; "#
    }

    /// A shell line that prints `yes` where the program is found, `no` where it isn't.
    public var presence: String {
        "/bin/sh -c " + Self.quote(locate + #" && echo yes"#) + " 2>/dev/null || echo no"
    }

    /// The vendor's installer, run on this Mac: each puts the program in the user's folder, where `copies` looks.
    public var installer: String {
        switch self {
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        // Codex has no installer script: OpenAI's whole package for this Mac — Codex and the programs it runs beside
        // it — checked against its SHA-256, where AI Studio keeps the agents it fetches.
        case .codex: AgentCatalog.codex.installScript(platform: Self.macPlatform) ?? "exit 3"
        case .opencode: "curl -fsSL https://opencode.ai/install | bash"
        case .kiro: "curl -fsSL https://cli.kiro.dev/install | bash"
        case .cursor: "curl -fsSL https://cursor.com/install | bash"
        }
    }

    /// Whether it is on this Mac.
    public func isInstalled() async -> Bool {
        let found = try? await LocalHost().run(presence, in: NSHomeDirectory(), timeout: .seconds(15))
        return found?.output.contains("yes") == true
    }

    /// Where it is on this Mac, to open it in Terminal and sign in.
    public func path() async -> String? {
        let found = try? await LocalHost().run(locate + #" && echo "$program""#, in: NSHomeDirectory(), timeout: .seconds(15))
        let path = found?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return found?.status == 0 && path.hasPrefix("/") ? path : nil
    }

    /// Runs the vendor's installer on this Mac.
    public func install() async throws {
        let done = try await LocalHost().run(installer, in: NSHomeDirectory(), timeout: .seconds(900))
        guard done.status == 0 else {
            throw HostFailure(done.timedOut ? "\(name)’s installer took too long." : String(done.output.suffix(600)))
        }
    }

    /// This Mac as the agents' builds name it.
    static var macPlatform: String {
        #if arch(arm64)
        "darwin-aarch64"
        #else
        "darwin-x86_64"
        #endif
    }

    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
