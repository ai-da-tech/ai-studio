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

    /// A role's mode until the user picks one: @dev edits on its own, @architect and the project's lead plan first,
    /// the rest ask.
    public static func suggested(for agentID: String) -> AgentMode {
        switch agentID {
        case "dev": .acceptEdits
        case "architect", "lead": .plan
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
    public static let planRefusal = "Plan mode: nothing may be changed yet. Keep exploring with tools that only read, then present your plan to the user — with present_plan, if you have it — and stop until they approve it."

    /// Added to the instructions of an agent that has `present_plan` in the plan mode: it asks for approval itself.
    public static let planToolInstructions = "You are in plan mode. Explore with tools that only read — no edits, no commands that change anything, no tasks created or handed out. Then call present_plan with a concise, step-by-step plan: what you will change and in which files, or which tasks you will give to whom. If the user approves it, carry it out at once; if not, stop and ask what to change. For a plain question that needs no changes, just answer."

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

    /// Shells and interpreters: harmless only running a file of the project, not code given on the command line or
    /// read from a pipe.
    static let interpreters: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "python", "python2", "python3",
                                            "perl", "ruby", "node", "deno", "bun", "php", "lua", "tclsh", "pwsh", "swift"]
    /// Interpreters' flags that take the code itself.
    static let inlineCode: Set<String> = ["-c", "-e", "-E", "--eval", "-p", "--print", "-r", "--command"]
    /// Commands that write where their last arguments point: harmless only within the folder.
    static let copying: Set<String> = ["cp", "mv", "ln", "install", "tee", "touch", "mkdir"]
    /// git's options before its subcommand that take a value.
    static let gitOptionsWithValue: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]

    public static func isHarmless(_ line: String) -> Bool {
        // Redirections to files outside the folder, command and process substitution aren't judged: they ask.
        for sign in ["`", "$(", "<(", ">(", ">/", "> /", "> ~", ">~", ">\"", "> \"", ">..", "> .."] where line.contains(sign) { return false }
        let separators = CharacterSet(charactersIn: ";|&\n")
        for part in line.components(separatedBy: separators) {
            // Quotes, a leading backslash (`\rm`) and subshell or group brackets don't change the command.
            var words = part.split(whereSeparator: \.isWhitespace).map { word in
                String(word).trimmingCharacters(in: CharacterSet(charactersIn: "\"'(){}\\"))
            }.filter { !$0.isEmpty }
            // Environment assignments before the command, and `env`/`time`/`command` in front of it.
            while let first = words.first, first.contains("=") && !first.hasPrefix("-") || ["env", "time", "command", "nice", "nohup", "builtin"].contains(first) {
                words.removeFirst()
            }
            guard let first = words.first else { continue }
            let command = first.split(separator: "/").last.map(String.init) ?? first
            let arguments = Array(words.dropFirst())
            if command == "git" {
                // The subcommand comes after git's own options, some of which take a value (`git -C dir push`).
                var index = 0
                while index < arguments.count, arguments[index].hasPrefix("-") {
                    index += gitOptionsWithValue.contains(arguments[index]) ? 2 : 1
                }
                let sub = index < arguments.count ? arguments[index] : ""
                if harmfulGit.contains(sub) { return false }
                // Deleting a branch or a tag, or dropping what was stashed, can't be undone.
                if ["branch", "tag"].contains(sub), words.contains(where: { ["-d", "-D", "--delete", "-f", "--force"].contains($0) }) { return false }
                if sub == "stash", words.contains(where: { ["drop", "clear"].contains($0) }) { return false }
                continue
            }
            if interpreters.contains(command) || command.hasPrefix("python") {
                // Code on the command line, or none at all — then it reads its code from a pipe.
                if arguments.contains(where: inlineCode.contains) || !arguments.contains(where: { !$0.hasPrefix("-") }) { return false }
                continue
            }
            if command == "find", arguments.contains(where: { ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls"].contains($0) }) {
                return false
            }
            // A copy, move or link to a place outside the folder.
            if copying.contains(command), arguments.contains(where: { $0.hasPrefix("/") || $0.hasPrefix("~") || $0.hasPrefix("..") || $0.contains("/../") }) {
                return false
            }
            if harmful.contains(command) {
                let sub = arguments.first { !$0.hasPrefix("-") } ?? arguments.first ?? ""
                if harmlessTools[command]?.contains(sub) == true { continue }
                return false
            }
        }
        return true
    }
}

/// Claude Code's ExitPlanMode for AI Studio's own agents: in the plan mode, the agent shows its plan and the user
/// approves it — after which the same turn carries it out — or keeps it planning.
public struct PresentPlanTool: Tool {
    public static let name = "present_plan"
    /// Shows the plan to the user; true once approved.
    let approve: @Sendable (String) async -> Bool
    /// Why the tool can't be used now — out of plan mode — or nil. A tool kept in the list and refusing keeps the
    /// agent's tools the same from turn to turn: a list that changes makes the provider read the whole
    /// conversation anew instead of from its prompt cache.
    let refusal: @Sendable () async -> String?

    public init(refusal: @escaping @Sendable () async -> String? = { nil }, approve: @escaping @Sendable (String) async -> Bool) {
        self.refusal = refusal
        self.approve = approve
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "In plan mode, show the user your plan for approval once you have explored enough. Approved, you leave plan mode and carry it out in the same turn.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["plan": .object(["type": .string("string"), "description": .string("The plan, in Markdown: the steps, the files, who does what.")])]),
                "required": .array([.string("plan")]),
            ]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        if let why = await refusal() { return ToolResult(why, isError: true) }
        guard let plan = arguments["plan"]?.stringValue, !plan.isEmpty else { return ToolResult("Give the plan in `plan`.", isError: true) }
        if await approve(plan) {
            return ToolResult("The user approved the plan and you are out of plan mode: carry it out now, step by step.")
        }
        return ToolResult("The user wants to keep planning. Stop here and ask what to change in the plan.", isError: true)
    }
}
