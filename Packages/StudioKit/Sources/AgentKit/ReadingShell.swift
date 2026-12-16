/// The shell for an agent that only reads, such as @architect: commands that only read and print — logs, files,
/// git's history, what runs — run without asking; any other is refused with a word for the model. Without it such
/// an agent had no shell at all and could read no log (the user, 2026-12-15).
public struct ReadingShell: Tool {
    public let shell: any Tool
    public let spec: ToolSpec

    public init(_ shell: any Tool) {
        self.shell = shell
        let base = shell.spec
        spec = ToolSpec(
            name: base.name,
            description: base.description.replacingOccurrences(of: " The user approves every command.", with: "")
                + " Only commands that read and print: cat, tail, grep, ls, find, log show, git log/diff/status, docker logs/ps, kubectl get/describe/logs and the like, joined with | && ;. Writing files (>), deleting and changing anything is refused.",
            inputSchema: base.inputSchema,
            risk: .read
        )
    }

    /// Reading where secrets live (`~/.ssh`, `.env`…) asks the user first, as the file tools do.
    public func spec(for arguments: JSONValue) -> ToolSpec {
        guard let command = arguments["command"]?.stringValue, ShellRisk.touchesSecrets(command) else { return spec }
        return ToolSpec(name: spec.name, description: spec.description, inputSchema: spec.inputSchema, risk: .read, alwaysAsks: true)
    }

    /// What the model is told about a command that would change something.
    public static let refusal = "Only commands that read may run here: this one could change something. Read with cat, tail, grep, ls, find, log show, git log/diff/status, docker logs, kubectl get… — and leave the changes to the agents that make them."

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let command = arguments["command"]?.stringValue, ShellRisk.onlyReads(command) else {
            return ToolResult(Self.refusal, isError: true)
        }
        return try await shell.call(arguments)
    }

    /// The tools of an agent that only reads: those that read, with the shell made a reading one. A screenshot still
    /// asks every time.
    public static func readOnly(_ tools: [any Tool]) -> [any Tool] {
        tools.compactMap { tool in
            if tool.spec.name == "shell" { return ReadingShell(tool) }
            // Pressing through an app's windows to look at them: each press the user's to allow.
            if askingEveryTime.contains(tool.spec.name) { return AskingEveryTime(tool) }
            return tool.spec.risk == .read ? tool : nil
        }
    }

    /// Tools that act in a Mac app's window — pressing, filling in, keys — which an agent that only reads still
    /// needs to look through the app's screens (the user, 2026-12-16: @architect should see the app itself).
    public static let askingEveryTime: Set<String> = ["app_press", "app_set_value", "app_keys"]
}

/// A tool an agent that only reads may use with the user's yes each time: counted as looking, so plan mode asks
/// rather than refuses.
struct AskingEveryTime: Tool {
    let tool: any Tool

    init(_ tool: any Tool) {
        self.tool = tool
    }

    var spec: ToolSpec {
        let spec = tool.spec
        return ToolSpec(name: spec.name, description: spec.description + " The user allows each call.", inputSchema: spec.inputSchema, risk: .read, alwaysAsks: true)
    }

    func spec(for arguments: JSONValue) -> ToolSpec { spec }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await tool.call(arguments)
    }
}
