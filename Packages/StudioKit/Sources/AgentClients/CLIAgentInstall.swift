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
            [local, #""$HOME"/.ai-studio/agents/codex/*/codex-*-apple-darwin"#]
                + editors.map { #""$HOME"/\#($0)/openai.chatgpt-*/bin/macos-*/codex"# }
        case .opencode:
            [#""$HOME"/.opencode/bin/opencode"#, local]
        case .copilot, .kiro, .cursor:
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
    public func found(running command: String) -> String {
        let arguments = command.hasPrefix(program) ? String(command.dropFirst(program.count)) : " " + command
        return "/bin/sh -c " + Self.quote(locate + "; " + companions + #"export PATH="$(dirname "$program"):$PATH"; exec "$program""# + arguments)
    }

    /// Codex since 0.174 runs its tools — the shell, reading files — through `codex-code-mode-host`, a release asset
    /// of its own: a copy without it beside it, in a folder the user can write, gets it once, checked against its
    /// SHA-256. Without it an agent on Codex can't touch the repository.
    var companions: String {
        guard self == .codex, case .binary(let builds) = AgentCatalog.codex.distribution else { return "" }
        let cases = [("Darwin arm64", "darwin-aarch64"), ("Darwin x86_64", "darwin-x86_64"), ("Linux aarch64", "linux-aarch64"), ("Linux arm64", "linux-aarch64"), ("Linux x86_64", "linux-x86_64")]
            .compactMap { uname, platform -> String? in
                guard let host = builds[platform]?.companions.first else { return nil }
                return "\"\(uname)\") url='\(host.archive)'; sha='\(host.sha256)'; file='\(host.file)';;"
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
        // Codex has no installer script: its release's macOS binary, unpacked into ~/.local/bin.
        case .codex: #"mkdir -p "$HOME/.local/bin" && curl -fsSL https://github.com/openai/codex/releases/latest/download/codex-aarch64-apple-darwin.tar.gz | tar -xz -C "$HOME/.local/bin" && mv -f "$HOME/.local/bin/codex-aarch64-apple-darwin" "$HOME/.local/bin/codex""#
        case .copilot: "curl -fsSL https://gh.io/copilot-install | bash"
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

    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
