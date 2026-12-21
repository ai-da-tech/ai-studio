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

    /// Keep actionable diagnostics even when a verbose build pushes them out of the tail.
    static func excerpt(_ text: String) -> String {
        guard text.utf8.count > 4_800, text.count > 4_800 else { return text }
        let boundary = text.index(text.endIndex, offsetBy: -1_800)
        let end = String(text[boundary...])
        var errors: [String] = [], warnings: [String] = []
        var seen = Set<String>()
        var row = 0
        var context = false
        let cutoff = text.lineRange(for: boundary..<boundary).upperBound
        text[..<cutoff].enumerateLines { line, stop in
            row += 1
            let lower = line.lowercased()
            let error = lower.contains("error:") || lower.contains("failed:") || lower.contains("recorded an issue")
                || lower.contains("undefined symbols") || lower.contains("exception:")
            let warning = lower.contains("warning:")
            if context, !error, !warning, !line.isEmpty {
                errors[errors.count - 1] += "\n  " + line.prefix(160)
            }
            context = false
            guard error || (warnings.count < 4 && warning) else { return }
            let snippet = line.count > 420 ? String(line.prefix(300)) + " … " + line.suffix(120) : line
            guard seen.insert(snippet).inserted else { return }
            let item = "L\(row) " + snippet
            if error { errors.append(item); context = true } else { warnings.append(item) }
            if errors.count >= 12 { stop = true }
        }
        let hint = "[… read_run_output with raw_tail=true for the last 12000 characters or start_line for earlier output …]\n"
        guard !errors.isEmpty || !warnings.isEmpty else { return hint + text.suffix(4_000) }
        var diagnostics = ""
        for item in errors + warnings where diagnostics.count + item.count < 2_800 {
            diagnostics += item + "\n"
        }
        return diagnostics + hint + end
    }

    static func describe(_ status: RunStatus, raw: Bool = false, startLine: Int? = nil) -> String {
        let state = switch status.state {
        case .running: "Still running."
        case .exited(let code): "Exited with status \(code)."
        case .stopped: "Stopped."
        case .failed(let message): "Couldn't start: \(message)"
        }
        let header = state + "\n\n"
        guard !status.output.isEmpty else { return header + "(no output yet)" }
        if let startLine {
            var row = 0
            var page = ""
            var length = 0
            status.output.enumerateLines { line, stop in
                row += 1
                guard row >= startLine else { return }
                length += line.count + 1
                if length > 12_000 {
                    if page.isEmpty { page = String(line.prefix(12_000)) + "\n[Line truncated.]" }
                    else { page += "[… continue with start_line=\(row) …]" }
                    stop = true
                } else { page += line + "\n" }
            }
            return header + (page.isEmpty ? "(no output at this line)" : page)
        }
        return header + (raw ? tail(status.output) : excerpt(status.output))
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
        let wait = min(max(arguments["wait_seconds"]?.intValue ?? 30, 1), 600)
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
            description: "Read a run's state, selected diagnostics and recent output. Use raw_tail for the last 12000 characters or start_line for a page from a 1-based line.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "description": .string("The configuration's name.")]),
                    "raw_tail": .object(["type": .string("boolean")]),
                    "start_line": .object(["type": .string("integer"), "minimum": .number(1)]),
                ]),
                "required": .array([.string("name")]),
            ]),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let name = try name(arguments)
        guard let status = await tools.controller.status(name) else { return ToolResult("“\(name)” hasn't run.", isError: true) }
        let start = arguments["start_line"]?.intValue
        if let start, start < 1 { throw RunToolError("start_line must be positive.") }
        return ToolResult(RunTools.describe(status, raw: arguments["raw_tail"] == .bool(true), startLine: start))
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
