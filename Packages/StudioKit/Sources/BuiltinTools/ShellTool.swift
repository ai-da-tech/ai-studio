import AgentKit
import Foundation

/// Runs a command in the user's login shell. It can do anything, so AI Studio asks before every call.
public struct ShellTool: Tool {
    public let spec = ToolSpec(
        name: "shell",
        description: "Run a command in zsh on this Mac, such as git log or swift build. The user approves every command. Output is stdout and stderr together.",
        inputSchema: schema([
            ("command", "string", "The command line."),
            ("directory", "string", "Folder to run in; default the home folder."),
            ("timeout", "integer", "Seconds before the command is stopped. Default 120, at most 600.")
        ], required: ["command"]),
        risk: .external,
        alwaysAsks: true
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let command = try arguments.string("command")
        let directory = resolvePath(arguments.optionalString("directory") ?? "~")
        let seconds = min(600, max(1, arguments.optionalInt("timeout") ?? 120))
        // A login shell, so PATH holds Homebrew and the user's other tools as in Terminal.
        let result = try await ProcessRunner.$liveOutput.withValue(ToolProgress.report) {
            try await ProcessRunner.run("/bin/zsh", ["-l", "-c", command], in: directory, timeout: .seconds(seconds), limit: 20_000)
        }
        var text = result.output.isEmpty ? "(no output)" : result.output
        if result.timedOut { text += "\n[stopped after \(seconds) s]" }
        return ToolResult("exit \(result.status)\n\(text)", isError: result.status != 0)
    }
}
