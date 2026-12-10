import Foundation


/// How freely an agent acts, as in Claude Code: switched under the message field (⇧Tab), with a default per role.
public enum AgentMode: String, Sendable, Codable, CaseIterable, Identifiable {
    /// Asks before edits and most commands; only looking runs on its own.
    case manual
    /// Edits files without asking; commands and what reaches others still ask.
    case acceptEdits
    /// Only looks, then presents a plan; changes nothing until another mode is chosen.
    case plan
    /// Runs what it judges lower-risk — edits and ordinary commands — and asks only before what could do harm.
    case auto

    public var id: String { rawValue }

    /// A role's mode until the user picks one: @dev edits on its own, @architect plans, the rest ask.
    public static func suggested(for agentID: String) -> AgentMode {
        switch agentID {
        case "dev": .acceptEdits
        case "architect": .plan
        default: .manual
        }
    }

    /// The modes an ACP agent may call this one, first found first: Claude Code's adapter offers default, acceptEdits,
    /// plan and bypassPermissions — Auto keeps acceptEdits there and judges the commands itself.
    public var agentNames: [String] {
        switch self {
        case .manual: ["default", "manual", "ask"]
        case .acceptEdits: ["acceptEdits", "accept_edits", "edit"]
        case .plan: ["plan", "architect"]
        case .auto: ["auto", "acceptEdits", "accept_edits", "code"]
        }
    }

    /// The next mode for ⇧Tab, in Claude Code's order.
    public var next: AgentMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    /// What the mode does with a call: run it, ask the user, or refuse it with a reason for the model.
    public enum Verdict: Equatable, Sendable {
        case allow
        case ask
        case refuse(String)
    }

    public func verdict(for call: ToolCall, spec: ToolSpec) -> Verdict {
        switch self {
        case .manual:
            return spec.risk == .read && !spec.alwaysAsks ? .allow : .ask
        case .acceptEdits:
            return spec.risk <= .write && !spec.alwaysAsks ? .allow : .ask
        case .plan:
            if spec.risk == .read { return spec.alwaysAsks ? .ask : .allow }
            return .refuse(Self.planRefusal)
        case .auto:
            if spec.risk == .read { return spec.alwaysAsks ? .ask : .allow }
            if spec.name == "shell", let command = call.arguments["command"]?.stringValue {
                return ShellRisk.isHarmless(command) ? .allow : .ask
            }
            return spec.risk == .write && !spec.alwaysAsks ? .allow : .ask
        }
    }

    /// What the model is told in the plan mode about a call that would change something.
    public static let planRefusal = "Plan mode: nothing may be changed yet. Keep exploring with tools that only read, then present your plan to the user and stop; they switch the mode when they approve it."

    /// Added to the agent's instructions in the plan mode.
    public static let planInstructions = "You are in plan mode. Explore with tools that only read — no edits, no commands that change anything. Then present a concise, step-by-step plan of the changes you would make, with the files involved, and stop. The user switches the mode when they approve it."
}

/// A quick look at a shell command line for the auto mode: harmless where every command in it only builds, tests or
/// looks, and nothing reaches past the machine, deletes, escalates or rewrites history.
public enum ShellRisk {
    /// Words that make a command line ask whatever else it does.
    static let harmful: [String] = [
        "sudo", "su", "doas", "rm", "rmdir", "shred", "dd", "mkfs", "diskutil", "chmod", "chown", "kill", "killall", "pkill",
        "launchctl", "shutdown", "reboot", "ssh", "scp", "sftp", "rsync", "curl", "wget", "nc", "ncat", "telnet", "ftp",
        "security", "defaults", "osascript", "crontab", "eval", "exec", "xargs", "open",
        "kubectl", "helm", "terraform", "aws", "gcloud", "az", "gh", "glab", "vault", "psql", "mysql", "mongosh", "redis-cli",
        "npm", "npx", "pnpm", "yarn", "pip", "pip3", "gem", "brew", "cargo", "docker", "podman", "colima", "sbx",
    ]
    /// Git's subcommands that change remote or published history, or throw work away.
    static let harmfulGit: Set<String> = ["push", "reset", "clean", "rebase", "filter-branch", "filter-repo", "gc", "prune", "reflog", "remote", "config", "update-ref", "checkout", "restore"]
    /// Package managers' subcommands that only build, test or look.
    static let harmlessTools: [String: Set<String>] = [
        "npm": ["test", "run", "ls", "list", "outdated", "view"],
        "pnpm": ["test", "run", "ls", "list", "outdated"],
        "yarn": ["test", "run", "list", "outdated"],
        "cargo": ["build", "test", "check", "run", "clippy", "fmt", "doc", "tree", "metadata"],
        "docker": ["ps", "images", "logs", "inspect", "version", "info"],
        "kubectl": ["get", "describe", "logs", "version", "explain", "top"],
        "helm": ["list", "status", "get", "template", "lint", "version"],
        "brew": ["list", "info", "search", "outdated", "--version"],
        "pip": ["list", "show", "freeze"],
        "pip3": ["list", "show", "freeze"],
        "gh": ["status"],
    ]

    public static func isHarmless(_ line: String) -> Bool {
        // Redirections to files outside the folder, command substitution and backgrounding aren't judged: they ask.
        if line.contains("`") || line.contains("$(") || line.contains(">/") || line.contains("> /") || line.contains("> ~") || line.contains(">~") { return false }
        let separators = CharacterSet(charactersIn: ";|&\n")
        for part in line.components(separatedBy: separators) {
            var words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            // Environment assignments before the command, and `env`/`time`/`command` in front of it.
            while let first = words.first, first.contains("=") && !first.hasPrefix("-") || ["env", "time", "command", "nice"].contains(first) {
                words.removeFirst()
            }
            guard let first = words.first else { continue }
            let command = first.split(separator: "/").last.map(String.init) ?? first
            if command == "git" {
                let sub = words.dropFirst().first { !$0.hasPrefix("-") } ?? ""
                if harmfulGit.contains(sub) { return false }
                // Deleting a branch or a tag, or dropping what was stashed, can't be undone.
                if ["branch", "tag"].contains(sub), words.contains(where: { ["-d", "-D", "--delete", "-f", "--force"].contains($0) }) { return false }
                if sub == "stash", words.contains(where: { ["drop", "clear"].contains($0) }) { return false }
                continue
            }
            if harmful.contains(command) {
                let sub = words.dropFirst().first { !$0.hasPrefix("-") } ?? words.dropFirst().first ?? ""
                if harmlessTools[command]?.contains(sub) == true { continue }
                return false
            }
        }
        return true
    }
}
