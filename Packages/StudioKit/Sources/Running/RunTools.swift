import AgentKit
import Foundation

/// What agents may do with a project's runs; the app's run panel does it, so the user sees every run an agent
/// starts.
public protocol RunController: Sendable {
    func configurations() async -> [RunConfiguration]
    /// Starts a configuration by name, or the one already running restarts.
    func start(_ name: String) async throws
    /// The run's state and its output so far; nil when it never ran.
    func status(_ name: String) async -> RunStatus?
    func stop(_ name: String) async
}

public struct RunStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case running
        case exited(Int32)
        case stopped
        case failed(String)
    }

    public let state: State
    public let output: String

    public init(state: State, output: String) {
        self.state = state
        self.output = output
    }
}

/// The agent's tools for a project's runs: list them, run one and wait a while for it, read its output, stop it.
public struct RunTools: Sendable {
    let controller: any RunController
    /// In a sandbox a run changes only the sandbox, so it may be allowed for an agent as a whole.
    let isSandbox: Bool

    public init(controller: any RunController, isSandbox: Bool) {
        self.controller = controller
        self.isSandbox = isSandbox
    }

    public var all: [any AgentKit.Tool] {
        [ListRuns(tools: self), StartRun(tools: self), ReadRun(tools: self), StopRun(tools: self)]
    }

    /// The last `limit` characters, the end of a log being what matters.
    static func tail(_ text: String, limit: Int = 12_000) -> String {
        text.count > limit ? "[…]\n" + text.suffix(limit) : text
    }

    static func describe(_ status: RunStatus) -> String {
        let state = switch status.state {
        case .running: "Still running."
        case .exited(let code): "Exited with status \(code)."
        case .stopped: "Stopped."
        case .failed(let message): "Couldn't start: \(message)"
        }
        return state + "\n\n" + (status.output.isEmpty ? "(no output yet)" : tail(status.output))
    }
}

private func name(_ arguments: JSONValue) throws -> String {
    guard let name = arguments["name"]?.stringValue, !name.isEmpty else { throw RunToolError("Missing argument: name.") }
    return name
}

struct RunToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct ListRuns: AgentKit.Tool {
    let tools: RunTools
    var spec: ToolSpec {
        ToolSpec(
            name: "list_run_configurations",
            description: "List what the project can run: VS Code tasks, Makefile targets, package scripts and the usual go/cargo/flutter/dotnet/swift commands, with the command each runs.",
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let all = await tools.controller.configurations()
        guard !all.isEmpty else { return ToolResult("Nothing to run was found in the project.") }
        return ToolResult(all.map { "\($0.title)\t\($0.command)\t(\($0.source.title)\($0.place.isEmpty ? "" : ", " + $0.place))" }.joined(separator: "\n"))
    }
}

private struct StartRun: AgentKit.Tool {
    let tools: RunTools
    var spec: ToolSpec {
        let description = "Run one of the project's run configurations by the name list_run_configurations gives, in the run panel the user sees. Waits up to wait_seconds (30 when left out) and returns its output; a server keeps running — read it later with read_run_output, end it with stop_run."
        let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "name": .object(["type": .string("string"), "description": .string("The configuration's name.")]),
                "wait_seconds": .object(["type": .string("integer"), "description": .string("How long to wait for it to finish, at most 600.")]),
            ]),
            "required": .array([.string("name")]),
        ])
        return tools.isSandbox
            ? ToolSpec(name: "run_configuration", description: description, inputSchema: schema, risk: .write)
            : ToolSpec(name: "run_configuration", description: description + " The user approves every run.", inputSchema: schema, risk: .external, alwaysAsks: true)
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let name = try name(arguments)
        try await tools.controller.start(name)
        let wait = min(max(arguments["wait_seconds"]?.numberValue.map(Int.init) ?? 30, 1), 600)
        let deadline = ContinuousClock.now + .seconds(wait)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(300))
            if let status = await tools.controller.status(name), status.state != .running {
                return ToolResult(RunTools.describe(status), isError: status.state != .exited(0))
            }
        }
        guard let status = await tools.controller.status(name) else { return ToolResult("The run didn't start.", isError: true) }
        return ToolResult(RunTools.describe(status))
    }
}

private struct ReadRun: AgentKit.Tool {
    let tools: RunTools
    var spec: ToolSpec {
        ToolSpec(
            name: "read_run_output",
            description: "Read a run's state and the end of its output, such as a server's log.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["name": .object(["type": .string("string"), "description": .string("The configuration's name.")])]),
                "required": .array([.string("name")]),
            ]),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let name = try name(arguments)
        guard let status = await tools.controller.status(name) else { return ToolResult("“\(name)” hasn't run.", isError: true) }
        return ToolResult(RunTools.describe(status))
    }
}

private struct StopRun: AgentKit.Tool {
    let tools: RunTools
    var spec: ToolSpec {
        ToolSpec(
            name: "stop_run",
            description: "Stop a run, and what it started.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["name": .object(["type": .string("string"), "description": .string("The configuration's name.")])]),
                "required": .array([.string("name")]),
            ]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let name = try name(arguments)
        await tools.controller.stop(name)
        return ToolResult("Stopped “\(name)”.")
    }
}
