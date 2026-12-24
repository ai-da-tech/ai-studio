import Foundation


/// How freely an agent acts, as in Claude Code: switched under the message field (⇧Tab), with a default per role.
public enum AgentMode: String, Sendable, Codable, CaseIterable, Identifiable {
    /// Asks before edits and most commands; only looking runs on its own.
    case manual
    /// Edits files without asking; commands and what reaches others still ask.
    case acceptEdits
    /// Only looks, then presents a plan; changes nothing until another mode is chosen.
    case plan
    /// Runs everything without asking — edits, commands, other apps, runs, paid calls within their daily limit: the
    /// user chose it, and a question in Auto is one they didn't want (the user, 2026-12-16).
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
    /// plan and bypassPermissions — Auto keeps acceptEdits there and lets every command through itself.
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
            // Looking runs on its own: a command line that only reads — a log, the code, git's history — too.
            if spec.name == "shell", let command = call.arguments["command"]?.stringValue, ShellRisk.onlyReads(command), !ShellRisk.touchesSecrets(command) { return .allow }
            return spec.risk == .read && !spec.alwaysAsks ? .allow : .ask
        case .acceptEdits:
            if spec.name == "shell", let command = call.arguments["command"]?.stringValue, ShellRisk.onlyReads(command), !ShellRisk.touchesSecrets(command) { return .allow }
            return spec.risk <= .write && !spec.alwaysAsks ? .allow : .ask
        case .plan:
            if spec.risk == .read { return spec.alwaysAsks ? .ask : .allow }
            // Reading through the shell is exploring, as in Claude Code's plan mode: @architect read no logs, its
            // every command refused (the user, 2026-12-15).
            if spec.name == "shell", let command = call.arguments["command"]?.stringValue, ShellRisk.onlyReads(command), !ShellRisk.touchesSecrets(command) { return .allow }
            return .refuse(Self.planRefusal)
        case .auto:
            return .allow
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

    /// Commands that only read and print, whatever their arguments.
    static let readers: Set<String> = [
        "cat", "head", "tail", "grep", "egrep", "fgrep", "ag", "ls", "wc", "cut",
        "tr", "column", "nl", "fold", "rev", "comm", "diff", "cmp", "file", "stat", "du", "df", "pwd", "echo", "printf", "which",
        "whereis", "type", "uname", "date", "whoami", "id", "hostname", "sw_vers", "uptime", "ps", "pgrep", "lsof", "netstat",
        "jq", "md5", "md5sum", "shasum", "sha256sum", "basename", "dirname", "realpath", "readlink", "strings", "otool",
        "nm", "hexdump", "od", "mdfind", "mdls", "true", "false", "test", "[", "seq", "getconf", "vm_stat",
    ]
    /// Commands that only read with these first words: `log show`, `git log`, `docker logs`.
    static let readingSubcommands: [String: Set<String>] = [
        "git": ["log", "show", "diff", "status", "blame", "annotate", "rev-parse", "rev-list", "ls-files", "ls-tree", "cat-file",
                "describe", "shortlog", "grep", "branch", "tag", "remote", "config", "for-each-ref", "merge-base", "name-rev", "whatchanged",
                "reflog", "stash"],
        "log": ["show", "stream"],
        "docker": ["ps", "images", "logs", "inspect", "version", "info", "top"],
        "kubectl": ["get", "describe", "logs", "version", "explain", "top", "api-resources", "api-versions", "cluster-info"],
        "helm": ["list", "status", "get", "history", "version", "show"],
        "brew": ["list", "info", "search", "outdated", "--version", "config", "deps"],
        "xcrun": ["simctl", "xcodebuild", "--find", "--show-sdk-path", "--show-sdk-version"],
        "xcodebuild": ["-list", "-showBuildSettings", "-version", "-showsdks", "-showdestinations"],
        "go": ["version", "env", "doc"],
        "swift": ["--version"],
        "npm": ["ls", "list", "view", "outdated"],
        "pip": ["list", "show", "freeze"],
        "pip3": ["list", "show", "freeze"],
        "defaults": ["read", "domains", "read-type"],
        "plutil": ["-p", "-lint"],
        "launchctl": ["list", "print"],
    ]
    /// git branch's and tag's flags that change them rather than list them.
    static let gitRefChanges: Set<String> = ["-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy", "-f", "--force", "-u",
                                             "--set-upstream-to", "--unset-upstream", "--edit-description"]
    /// find's actions that change files or run commands.
    static let findActions: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"]

    /// Whether a command line only reads and prints — files, logs, git's history, what runs — with no file written
    /// (output to /dev/null aside), nothing run and nothing changed: what a role that only looks may run on its own.
    public static func onlyReads(_ line: String) -> Bool {
        var text = line
        for redirect in ["2>&1", "2>/dev/null", ">/dev/null", "> /dev/null"] { text = text.replacingOccurrences(of: redirect, with: " ") }
        for sign in ["`", "$(", "<(", ">(", ">"] where text.contains(sign) { return false }
        // `a & b` runs a in the background: only `&&`, `||`, `;`, `|` and new lines join reading commands.
        if text.replacingOccurrences(of: "&&", with: "").contains("&") { return false }
        for part in text.components(separatedBy: CharacterSet(charactersIn: ";|&\n")) {
            var words = part.split(whereSeparator: \.isWhitespace).map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"'(){}\\")) }
                .filter { !$0.isEmpty }
            while let first = words.first, first.contains("=") && !first.hasPrefix("-") || ["time", "command", "builtin", "nice"].contains(first) {
                words.removeFirst()
            }
            guard let first = words.first else { continue }
            let command = first.split(separator: "/").last.map(String.init) ?? first
            var arguments = Array(words.dropFirst())
            if readers.contains(command) { continue }
            switch command {
            case "find":
                if arguments.contains(where: findActions.contains) { return false }
                continue
            case "sed":
                // Printing lines only: `sed -n '10,20p' file`, `sed -n '/start/,/end/p'`; any other script may write or run.
                let printing = #"^(\d+|\$|/[^/]*/)(,(\d+|\$|/[^/]*/))?p$"#
                guard arguments.contains("-n") else { return false }
                let rest = arguments.filter { !["-n", "-E", "-r"].contains($0) }
                guard let script = rest.first, script.range(of: printing, options: .regularExpression) != nil,
                      !rest.dropFirst().contains(where: { $0.hasPrefix("-") }) else { return false }
                continue
            case "yq":
                // `-i` / `--inplace` (also inside a cluster such as `-ei`) rewrites the file.
                if arguments.contains(where: { $0 == "--inplace" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("i")) }) { return false }
                continue
            case "xxd":
                // `-r` turns hex back into bytes, and a second file argument is where it writes.
                if arguments.contains(where: { $0 == "-revert" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("r")) }) { return false }
                if arguments.filter({ !$0.hasPrefix("-") }).count > 1 { return false }
                continue
            case "rg":
                // `--pre` runs a program on every file; `--hostname-bin` runs one too.
                if arguments.contains(where: { ["--pre", "--pre-glob", "--hostname-bin"].contains(String($0.split(separator: "=").first ?? "")) }) { return false }
                continue
            case "sort", "tree":
                // `-o file` writes one.
                if arguments.contains(where: { $0 == "-o" || $0.hasPrefix("--output") }) { return false }
                continue
            case "uniq":
                // `uniq in out` writes out.
                if arguments.filter({ !$0.hasPrefix("-") }).count > 1 { return false }
                continue
            case "sysctl":
                if arguments.contains(where: { $0 == "-w" || $0.contains("=") }) { return false }
                continue
            case "awk":
                if arguments.contains(where: { $0.contains("system") || $0.contains("getline") || $0.contains("close(") }) { return false }
                continue
            default:
                break
            }
            guard let subcommands = readingSubcommands[command] else { return false }
            if command == "git" {
                // git's own options first, some taking a value (`git -C dir log`).
                while let option = arguments.first, option.hasPrefix("-") {
                    arguments.removeFirst(gitOptionsWithValue.contains(option) && arguments.count > 1 ? 2 : 1)
                }
            }
            guard let sub = arguments.first, subcommands.contains(sub) else { return false }
            let rest = Array(arguments.dropFirst())
            // `git diff --output=file` writes one.
            if command == "git", rest.contains(where: { $0.hasPrefix("--output") }) { return false }
            switch (command, sub) {
            case ("go", "env"):
                if rest.contains(where: { $0 == "-w" || $0 == "-u" }) { return false }
            case ("xcrun", "simctl"):
                guard rest.first == "list" else { return false }
            case ("xcrun", "xcodebuild"):
                guard let flag = rest.first, readingSubcommands["xcodebuild"]!.contains(flag) else { return false }
            case ("git", "branch"), ("git", "tag"):
                // Listing: flags only, or a pattern after --list.
                if rest.contains(where: { gitRefChanges.contains(String($0.split(separator: "=").first ?? "")) }) { return false }
                // A tag made: annotated or signed.
                if sub == "tag", rest.contains(where: { ["-a", "--annotate", "-s", "--sign", "-u", "--local-user"].contains($0) }) { return false }
                if rest.contains(where: { !$0.hasPrefix("-") }), !rest.contains(where: { ["-l", "--list", "--contains", "--merged", "--no-merged", "--points-at"].contains($0) }) {
                    return false
                }
            case ("git", "stash"):
                guard rest.first == "list" || rest.first == "show" else { return false }
            case ("git", "reflog"):
                guard rest.first.map({ $0 == "show" || $0.hasPrefix("-") }) ?? true else { return false }
            case ("git", "config"):
                guard rest.contains(where: { ["--get", "--get-all", "--list", "-l", "--get-regexp"].contains($0) }) else { return false }
            case ("git", "remote"):
                guard rest.isEmpty || rest == ["-v"] || rest == ["--verbose"] || rest.first == "get-url" || rest.first == "show" else { return false }
            default:
                break
            }
        }
        return true
    }

    /// Where secrets live, as a command line names them: hidden folders of the home folder (`~/.ssh`, `~/.aws`…),
    /// `.env` files, keys, the keychains, a cluster's secrets. Reading them asks first, as the file tools do.
    public static func touchesSecrets(_ line: String) -> Bool {
        let lower = line.lowercased()
        let places = ["~/.", "$home/.", "${home}/.", ".env", ".netrc", ".pem", ".p12", ".key", "keychain", "id_rsa", "id_ed25519", "id_ecdsa",
                      "/.ssh", "/.aws", "/.kube", "/.docker", "/.gnupg", "/.config", "/.npmrc", "/.pypirc", "credentials", "ai studio signing"]
        if places.contains(where: lower.contains) { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false).lowercased()
        if lower.contains(home.hasSuffix("/") ? home + "." : home + "/.") { return true }
        // kubectl get secret(s), helm get values: a cluster's secrets.
        let words = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.contains("kubectl"), words.contains(where: { $0.hasPrefix("secret") || $0.hasPrefix("secrets/") }) { return true }
        if words.contains("helm"), words.contains("values") { return true }
        return false
    }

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
