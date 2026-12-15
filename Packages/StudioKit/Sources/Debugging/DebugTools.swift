import AgentKit
import Foundation

/// What to debug: a `launch.json` configuration or compound by name, or an entry point the editor would mark —
/// a file's `main` or one of its tests — debugged as a configuration made on the spot.
public enum DebugTarget: Sendable, Equatable {
    case configuration(String)
    /// A path on the host; `function` names the test or benchmark, the file's first entry point when nil.
    case entry(file: String, function: String?)
    /// An Xcode scheme's app or a Swift package's executable on this Mac, or on a simulator when `simulator` is
    /// given (`booted` for the running one); in the repository `folder`, the project's first when nil.
    case xcode(folder: String?, scheme: String?, simulator: String?)
    /// A native Android app (Java or Kotlin) built with Gradle on this Mac and debugged on a device or emulator here;
    /// `folder` holds gradlew, the project's first when nil.
    case android(folder: String?, device: String?)
}

/// A debug session's state, cheap to ask for while waiting.
public struct DebugStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case starting
        case running
        case stopped(reason: String)
        case ended
        case failed(String)
    }

    public let name: String
    public let state: State
    /// How many times the program has stopped so far, so a step can wait for the next stop.
    public let stops: Int

    public init(name: String, state: State, stops: Int) {
        self.name = name
        self.state = state
        self.stops = stops
    }

    var isSettled: Bool {
        switch state {
        case .starting, .running: false
        case .stopped, .ended, .failed: true
        }
    }
}

/// A scope's variables, one level deep.
public struct DebugScopeValues: Sendable, Equatable {
    public let name: String
    public let variables: [DebugVariable]

    public init(name: String, variables: [DebugVariable]) {
        self.name = name
        self.variables = variables
    }
}

/// What an agent sees of a session: its state and, while it is stopped, where and with what values.
public struct DebugSnapshot: Sendable, Equatable {
    public let status: DebugStatus
    public let thread: Int?
    public let frames: [DebugFrame]
    /// The top frame's scopes, those cheap to read.
    public let scopes: [DebugScopeValues]
    public let console: String

    public init(status: DebugStatus, thread: Int? = nil, frames: [DebugFrame] = [], scopes: [DebugScopeValues] = [], console: String = "") {
        self.status = status
        self.thread = thread
        self.frames = frames
        self.scopes = scopes
        self.console = console
    }
}

/// What agents may do with a project's debugging; the app's debug panel does it, so the user sees each session
/// an agent starts, its breakpoints in the editor and where the program stopped.
/// A nil `session` means the latest one.
public protocol DebugController: Sendable {
    /// The names of the `launch.json` configurations and compounds.
    func configurations() async -> [String]
    /// Starts a session, or starts it over; returns its name.
    func start(_ target: DebugTarget) async throws -> String
    func status(_ session: String?) async -> DebugStatus?
    func snapshot(_ session: String?) async -> DebugSnapshot?
    /// One-based lines by file path on the host.
    func breakpoints() async -> [String: [Int]]
    func setBreakpoint(_ path: String, line: Int, enabled: Bool) async
    func step(_ step: DebugSession.Step, session: String?) async throws
    func evaluate(_ expression: String, session: String?) async throws -> String
    func stop(_ session: String?) async
    /// Sets a breakpoint that stops only when `condition` holds, or logs `logMessage` instead of stopping.
    func setBreakpoint(_ path: String, line: Int, condition: String?, logMessage: String?) async
    /// Whether the target runs on this Mac though the project is elsewhere: on a copy here, as `debug_on_mac` does.
    func goesToMac(_ target: DebugTarget) async -> Bool
}

extension DebugController {
    public func goesToMac(_ target: DebugTarget) async -> Bool {
        switch target {
        case .xcode, .android: true
        case .configuration, .entry: false
        }
    }

    public func setBreakpoint(_ path: String, line: Int, condition: String?, logMessage: String?) async {
        await setBreakpoint(path, line: line, enabled: true)
    }
}

/// The agent's debugging tools: start a session at breakpoints, see where it stopped and the values there,
/// step, evaluate, stop.
public struct DebugTools: Sendable {
    let controller: any DebugController
    /// The main repository on the host, where relative paths start.
    let root: String
    /// In a sandbox a program changes only the sandbox, so starting one may be allowed for an agent as a whole.
    let isSandbox: Bool

    /// The project builds for Apple's platforms or Flutter: Xcode apps and devices are debugged on this Mac.
    let offersMac: Bool

    public init(controller: any DebugController, root: String, isSandbox: Bool, offersMac: Bool = false) {
        self.controller = controller
        self.root = root
        self.isSandbox = isSandbox
        self.offersMac = offersMac
    }

    public static let names: Set<String> = [
        "list_debug_configurations", "set_breakpoint", "start_debugging", "debug_state", "debug_step", "debug_evaluate", "stop_debugging", "debug_on_mac",
    ]

    public var all: [any AgentKit.Tool] {
        [ListDebugConfigurations(tools: self), SetBreakpoint(tools: self), StartDebugging(tools: self),
         DebugState(tools: self), DebugStep(tools: self), DebugEvaluate(tools: self), StopDebugging(tools: self)]
            + (offersMac ? [DebugOnMac(tools: self)] : [])
    }

    func resolve(_ path: String) -> String {
        let path = path.trimmingCharacters(in: .whitespaces)
        return path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
    }

    /// Waits until the session stops anew, ends or fails, or `seconds` pass; then describes it.
    func settle(_ session: String?, after stops: Int, seconds: Int) async throws -> ToolResult {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            guard let status = await controller.status(session) else { break }
            if status.isSettled, status.stops > stops || !isStopped(status) { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let snapshot = await controller.snapshot(session) else { return ToolResult("There is no debug session.", isError: true) }
        if case .failed = snapshot.status.state { return ToolResult(Self.describe(snapshot), isError: true) }
        return ToolResult(Self.describe(snapshot))
    }

    private func isStopped(_ status: DebugStatus) -> Bool {
        if case .stopped = status.state { true } else { false }
    }

    static func describe(_ snapshot: DebugSnapshot) -> String {
        let status = snapshot.status
        var lines: [String] = []
        switch status.state {
        case .starting: lines.append("“\(status.name)” is starting.")
        case .running: lines.append("“\(status.name)” is running; it hasn't stopped at a breakpoint yet.")
        case .stopped(let reason): lines.append("“\(status.name)” stopped" + (reason.isEmpty ? "." : ": \(reason)."))
        case .ended: lines.append("“\(status.name)” ended.")
        case .failed(let message): lines.append("“\(status.name)” failed: \(message)")
        }
        if !snapshot.frames.isEmpty {
            lines.append("\nStack" + (snapshot.thread.map { " of thread \($0)" } ?? "") + ":")
            for (index, frame) in snapshot.frames.prefix(20).enumerated() {
                let place = frame.path.map { " — \($0):\(frame.line)" } ?? ""
                lines.append("  #\(index) \(frame.name)\(place)")
            }
            if snapshot.frames.count > 20 { lines.append("  … \(snapshot.frames.count - 20) more") }
        }
        for scope in snapshot.scopes {
            lines.append("\n\(scope.name):")
            if scope.variables.isEmpty { lines.append("  (none)") }
            for variable in scope.variables.prefix(60) {
                let type = variable.type.map { " (\($0))" } ?? ""
                let more = variable.reference > 0 ? "  [has members; debug_evaluate to look inside]" : ""
                lines.append("  \(variable.name)\(type) = \(clip(variable.value, 300))\(more)")
            }
            if scope.variables.count > 60 { lines.append("  … \(scope.variables.count - 60) more") }
        }
        let console = snapshot.console.trimmingCharacters(in: .whitespacesAndNewlines)
        if !console.isEmpty {
            lines.append("\nConsole (the end):\n" + String(console.suffix(4_000)))
        }
        return lines.joined(separator: "\n")
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: "⏎")
        return single.count > limit ? single.prefix(limit) + "…" : single
    }
}

struct DebugToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func object(_ properties: [String: (String, String)], required: [String] = []) -> JSONValue {
    .object([
        "type": .string("object"),
        "properties": .object(properties.mapValues { .object(["type": .string($0.0), "description": .string($0.1)]) }),
        "required": .array(required.map(JSONValue.string)),
    ])
}

private let sessionArgument = ("string", "The session's name; the latest when left out.")

private func session(_ arguments: JSONValue) -> String? {
    arguments["session"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
}

private struct ListDebugConfigurations: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "list_debug_configurations",
            description: "List the project's debug configurations (from .vscode/launch.json) and the breakpoints set. Without a configuration, start_debugging can also debug a file's main or one of its tests.",
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let names = await tools.controller.configurations()
        var text = names.isEmpty ? "No launch.json configurations." : "Configurations:\n" + names.map { "- \($0)" }.joined(separator: "\n")
        let breakpoints = await tools.controller.breakpoints()
        text += breakpoints.isEmpty ? "\n\nNo breakpoints." : "\n\nBreakpoints:\n" + breakpoints.keys.sorted().map { path in
            "- \(path): " + (breakpoints[path] ?? []).map(String.init).joined(separator: ", ")
        }.joined(separator: "\n")
        return ToolResult(text)
    }
}

private struct SetBreakpoint: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "set_breakpoint",
            description: "Set or clear a breakpoint at a line of a file; the user sees it in the editor, and running sessions get it at once. Relative paths start at \(tools.root).",
            inputSchema: object([
                "path": ("string", "The file."),
                "line": ("integer", "The line, from 1."),
                "enabled": ("boolean", "False clears it; true when left out."),
                "condition": ("string", "Stop only when this expression, in the program's language, is true."),
                "log_message": ("string", "Log this to the debug console instead of stopping; {expression} is replaced by its value."),
            ], required: ["path", "line"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let path = arguments["path"]?.stringValue, !path.isEmpty else { throw DebugToolError("Missing argument: path.") }
        guard let line = arguments["line"]?.intValue, line > 0 else { throw DebugToolError("The line must be a number from 1.") }
        let enabled = arguments["enabled"] != .bool(false)
        let resolved = tools.resolve(path)
        let condition = arguments["condition"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let logMessage = arguments["log_message"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if enabled, condition != nil || logMessage != nil {
            await tools.controller.setBreakpoint(resolved, line: line, condition: condition, logMessage: logMessage)
        } else {
            await tools.controller.setBreakpoint(resolved, line: line, enabled: enabled)
        }
        let lines = await tools.controller.breakpoints()[resolved] ?? []
        return ToolResult("Breakpoints in \(resolved): " + (lines.isEmpty ? "none" : lines.map(String.init).joined(separator: ", ")) + ".")
    }
}

private struct StartDebugging: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        let description = "Start debugging in the debug panel the user sees, with the breakpoints set: a launch.json configuration by name, or a file's main or test (file, and function for a test). Waits up to wait_seconds (60 when left out) for the program to stop at a breakpoint or end, then shows where it stopped, the stack and the variables. A session of the same name starts over."
        let schema = object([
            "name": ("string", "A launch.json configuration or compound."),
            "file": ("string", "Instead of name: a Go, Python (a script or a pytest test), Rust, C, C++, Objective-C, Swift, Dart or Flutter, JavaScript or TypeScript file to debug — it is built first where it must be; relative paths start at \(tools.root)."),
            "function": ("string", "With file: the test or benchmark to debug, such as TestParse; the file's main when left out."),
            "wait_seconds": ("integer", "How long to wait for a stop, at most 600."),
        ])
        return tools.isSandbox
            ? ToolSpec(name: "start_debugging", description: description, inputSchema: schema, risk: .write)
            : ToolSpec(name: "start_debugging", description: description + " The user approves every start.", inputSchema: schema, risk: .external, alwaysAsks: true)
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let target: DebugTarget
        if let name = arguments["name"]?.stringValue, !name.isEmpty {
            target = .configuration(name)
        } else if let file = arguments["file"]?.stringValue, !file.isEmpty {
            target = .entry(file: tools.resolve(file), function: arguments["function"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        } else {
            throw DebugToolError("Give a configuration's name, or a file.")
        }
        let wait = min(max(arguments["wait_seconds"]?.intValue ?? 60, 1), 600)
        // Allowed without asking in a sandbox only because it stays there.
        if tools.isSandbox, await tools.controller.goesToMac(target) {
            throw DebugToolError("This runs on the Mac — an Apple app, a Swift package for the Mac, or a device of the Mac's: start it with debug_on_mac, which the user approves.")
        }
        let name = try await tools.controller.start(target)
        return try await tools.settle(name, after: 0, seconds: wait)
    }
}

/// Debugging on this Mac for a project elsewhere: what only the Mac runs — an Xcode app on the Mac or a simulator,
/// a Swift package for the Mac, a Flutter app on a device here — on a copy of the working copy brought here, with
/// breakpoints and the stack on the project's files. It runs the project's code on the Mac, so it always asks.
private struct DebugOnMac: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "debug_on_mac",
            description: "Debug on this Mac what only the Mac runs, from a copy of the project's working copy brought here (uncommitted changes included), with the breakpoints set; the stack and breakpoints use the project's paths. Either an Xcode scheme's app or a Swift package's executable (xcode_scheme, on the Mac or a simulator), a native Android app in Java or Kotlin (android: built with its Gradle wrapper, installed on a running device or emulator, joined over JDWP), or, as start_debugging takes them, a launch.json configuration or a file — a Swift package for the Mac, a Flutter app on a device of the Mac's. Waits up to wait_seconds (120 when left out) for a stop, then shows where. The user approves every start.",
            inputSchema: object([
                "xcode_scheme": ("string", "An Xcode scheme or package product to build and debug; \"\" finds it (the one named as the project)."),
                "simulator": ("string", "With xcode_scheme: a simulator's UDID, or \"booted\", to debug there instead of on the Mac."),
                "android": ("boolean", "Debug the native Android app whose gradlew is in folder (or its android folder)."),
                "device": ("string", "With android: the device's or emulator's serial; the only running one when left out."),
                "folder": ("string", "With xcode_scheme or android: the folder with the project, Package.swift or gradlew, relative to \(tools.root); the project's folder when left out."),
                "name": ("string", "A launch.json configuration or compound."),
                "file": ("string", "A file's main or test, as start_debugging takes it."),
                "function": ("string", "With file: the test to debug."),
                "wait_seconds": ("integer", "How long to wait for a stop, at most 900."),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let target: DebugTarget
        if arguments["android"] == .bool(true) {
            target = .android(folder: arguments["folder"]?.stringValue.flatMap { $0.isEmpty ? nil : tools.resolve($0) },
                              device: arguments["device"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        } else if let scheme = arguments["xcode_scheme"]?.stringValue {
            target = .xcode(folder: arguments["folder"]?.stringValue.flatMap { $0.isEmpty ? nil : tools.resolve($0) },
                            scheme: scheme.isEmpty ? nil : scheme,
                            simulator: arguments["simulator"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        } else if let name = arguments["name"]?.stringValue, !name.isEmpty {
            target = .configuration(name)
        } else if let file = arguments["file"]?.stringValue, !file.isEmpty {
            target = .entry(file: tools.resolve(file), function: arguments["function"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        } else {
            throw DebugToolError("Give xcode_scheme, android, a configuration's name, or a file.")
        }
        let wait = min(max(arguments["wait_seconds"]?.intValue ?? 120, 1), 900)
        let name = try await tools.controller.start(target)
        return try await tools.settle(name, after: 0, seconds: wait)
    }
}

private struct DebugState: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "debug_state",
            description: "Show a debug session's state: while it is stopped, where, the stack and the variables of the top frame; and the end of its console.",
            inputSchema: object(["session": sessionArgument]),
            risk: .read
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let snapshot = await tools.controller.snapshot(session(arguments)) else { return ToolResult("There is no debug session.", isError: true) }
        return ToolResult(DebugTools.describe(snapshot))
    }
}

private struct DebugStep: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "debug_step",
            description: "Move a stopped program on: continue (to the next breakpoint), next (the next line), step_in, step_out; or pause a running one. Waits up to wait_seconds (15 when left out) for it to stop again, then shows where.",
            inputSchema: object([
                "action": ("string", "continue, next, step_in, step_out or pause."),
                "session": sessionArgument,
                "wait_seconds": ("integer", "How long to wait for the next stop, at most 600."),
            ], required: ["action"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let steps: [String: DebugSession.Step] = ["continue": .continue, "next": .next, "step_in": .stepIn, "step_out": .stepOut, "pause": .pause]
        guard let action = arguments["action"]?.stringValue, let step = steps[action] else {
            throw DebugToolError("The action is one of continue, next, step_in, step_out, pause.")
        }
        let name = session(arguments)
        guard let before = await tools.controller.status(name) else { return ToolResult("There is no debug session.", isError: true) }
        try await tools.controller.step(step, session: name)
        let wait = min(max(arguments["wait_seconds"]?.intValue ?? 15, 1), 600)
        return try await tools.settle(before.name, after: before.stops, seconds: wait)
    }
}

private struct DebugEvaluate: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "debug_evaluate",
            description: "Evaluate an expression in the stopped program's top frame, as the debug console does: a variable's fields, an element, a call. Calls run the program's code.",
            inputSchema: object(["expression": ("string", "The expression, in the program's language."), "session": sessionArgument], required: ["expression"]),
            risk: tools.isSandbox ? .write : .external
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let expression = arguments["expression"]?.stringValue, !expression.isEmpty else { throw DebugToolError("Missing argument: expression.") }
        let value = try await tools.controller.evaluate(expression, session: session(arguments))
        return ToolResult(value.count > 20_000 ? value.prefix(20_000) + "\n[cut]" : value)
    }
}

private struct StopDebugging: AgentKit.Tool {
    let tools: DebugTools
    var spec: ToolSpec {
        ToolSpec(
            name: "stop_debugging",
            description: "End a debug session: a launched program is stopped, an attached one keeps running.",
            inputSchema: object(["session": sessionArgument]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let status = await tools.controller.status(session(arguments)) else { return ToolResult("There is no debug session.", isError: true) }
        await tools.controller.stop(status.name)
        return ToolResult("Ended “\(status.name)”.")
    }
}
