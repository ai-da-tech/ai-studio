import AgentKit
@testable import Debugging
import Environments
import Foundation
import Synchronization
import Testing

/// A debugger whose program stops at line 10 when started and one line further on each step,
/// a moment after it is asked to.
private final class FakeDebugger: DebugController, Sendable {
    struct State {
        var status: DebugStatus?
        var line = 10
        var breakpoints: [String: [Int]] = [:]
        var started: [DebugTarget] = []
        var stopped = false
    }

    let state = Mutex(State())

    func configurations() async -> [String] { ["Server"] }

    func start(_ target: DebugTarget) async throws -> String {
        state.withLock {
            $0.started.append(target)
            $0.status = DebugStatus(name: "Server", state: .running, stops: 0)
        }
        settleSoon()
        return "Server"
    }

    private func settleSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            state.withLock { $0.status = DebugStatus(name: "Server", state: .stopped(reason: "breakpoint"), stops: ($0.status?.stops ?? 0) + 1) }
        }
    }

    func status(_ session: String?) async -> DebugStatus? { state.withLock { $0.status } }

    func snapshot(_ session: String?) async -> DebugSnapshot? {
        state.withLock { state in
            state.status.map { status in
                DebugSnapshot(
                    status: status, thread: 1,
                    frames: [DebugFrame(id: 1, name: "main.handle", path: "/repo/main.go", line: state.line, column: 1)],
                    scopes: [DebugScopeValues(name: "Locals", variables: [
                        DebugVariable(name: "count", value: "\(state.line)", type: "int", reference: 0),
                        DebugVariable(name: "user", value: "{Name: \"Ann\"}", type: "*User", reference: 7),
                    ])],
                    console: "listening on :8080\n"
                )
            }
        }
    }

    func breakpoints() async -> [String: [Int]] { state.withLock { $0.breakpoints } }

    func setBreakpoint(_ path: String, line: Int, enabled: Bool) async {
        state.withLock { state in
            var lines = Set(state.breakpoints[path] ?? [])
            if enabled { lines.insert(line) } else { lines.remove(line) }
            state.breakpoints[path] = lines.isEmpty ? nil : lines.sorted()
        }
    }

    func step(_ step: DebugSession.Step, session: String?) async throws {
        state.withLock {
            $0.line += 1
            $0.status = DebugStatus(name: "Server", state: .running, stops: $0.status?.stops ?? 0)
        }
        settleSoon()
    }

    func evaluate(_ expression: String, session: String?) async throws -> String { "\(expression) = 42" }

    func stop(_ session: String?) async {
        state.withLock {
            $0.stopped = true
            $0.status = DebugStatus(name: "Server", state: .ended, stops: $0.status?.stops ?? 0)
        }
    }
}

@Suite struct DebugToolsTests {
    private func tool(_ name: String, _ tools: DebugTools) throws -> any AgentKit.Tool {
        try #require(tools.all.first { $0.spec.name == name })
    }

    @Test func anAgentDebugsFromABreakpointToTheNextLine() async throws {
        let debugger = FakeDebugger()
        let tools = DebugTools(controller: debugger, root: "/repo", isSandbox: false)

        let set = try await tool("set_breakpoint", tools).call(.object(["path": .string("main.go"), "line": .number(10)]))
        #expect(set.content == "Breakpoints in /repo/main.go: 10.")

        let started = try await tool("start_debugging", tools).call(.object(["name": .string("Server"), "wait_seconds": .number(5)]))
        #expect(debugger.state.withLock { $0.started } == [.configuration("Server")])
        #expect(started.content.hasPrefix("“Server” stopped: breakpoint."))
        #expect(started.content.contains("#0 main.handle — /repo/main.go:10"))
        #expect(started.content.contains("count (int) = 10"))
        #expect(started.content.contains("user (*User) = {Name: \"Ann\"}  [has members"))
        #expect(started.content.contains("listening on :8080"))

        // The step waits for the next stop instead of answering while the program is still at the old one.
        let stepped = try await tool("debug_step", tools).call(.object(["action": .string("next")]))
        #expect(stepped.content.contains("main.go:11"))
        #expect(stepped.content.contains("count (int) = 11"))

        let value = try await tool("debug_evaluate", tools).call(.object(["expression": .string("user.Age")]))
        #expect(value.content == "user.Age = 42")

        let ended = try await tool("stop_debugging", tools).call(.object([:]))
        #expect(ended.content == "Ended “Server”.")
        #expect(debugger.state.withLock { $0.stopped })
    }

    @Test func aFileIsDebuggedByItsEntryPoint() async throws {
        let debugger = FakeDebugger()
        let tools = DebugTools(controller: debugger, root: "/repo", isSandbox: false)
        _ = try await tool("start_debugging", tools).call(.object(["file": .string("pkg/parse_test.go"), "function": .string("TestParse"), "wait_seconds": .number(5)]))
        #expect(debugger.state.withLock { $0.started } == [.entry(file: "/repo/pkg/parse_test.go", function: "TestParse")])
        await #expect(throws: (any Error).self) { try await tool("start_debugging", tools).call(.object([:])) }
        await #expect(throws: (any Error).self) { try await tool("debug_step", tools).call(.object(["action": .string("jump")])) }
    }

    @Test func startingAProgramAsksExceptInASandbox() throws {
        let outside = DebugTools(controller: FakeDebugger(), root: "/repo", isSandbox: false)
        let start = try tool("start_debugging", outside).spec
        #expect(start.risk == .external && start.alwaysAsks)
        #expect(try tool("debug_evaluate", outside).spec.risk == .external)
        #expect(try tool("debug_state", outside).spec.risk == .read)

        let inside = DebugTools(controller: FakeDebugger(), root: "/repo", isSandbox: true)
        let sandboxed = try tool("start_debugging", inside).spec
        #expect(sandboxed.risk == .write && !sandboxed.alwaysAsks)
        #expect(Set(outside.all.map(\.spec.name)) == DebugTools.names.subtracting(["debug_on_mac"]))
    }

    /// A project elsewhere: what runs on this Mac goes through debug_on_mac, which always asks, never through the
    /// sandbox's start_debugging, which doesn't.
    @Test func whatRunsOnTheMacAlwaysAsks() async throws {
        let debugger = FakeDebugger()
        let tools = DebugTools(controller: debugger, root: "/repo", isSandbox: true, offersMac: true)
        #expect(Set(tools.all.map(\.spec.name)) == DebugTools.names)
        let onMac = try tool("debug_on_mac", tools).spec
        #expect(onMac.risk == .external && onMac.alwaysAsks)
        _ = try await tool("debug_on_mac", tools).call(.object(["xcode_scheme": .string(""), "simulator": .string("booted"), "wait_seconds": .number(1)]))
        #expect(debugger.state.withLock { $0.started } == [.xcode(folder: nil, scheme: nil, simulator: "booted")])
        // The fake says an Xcode target goes to the Mac, as the app does.
        #expect(await debugger.goesToMac(.xcode(folder: nil, scheme: "App", simulator: nil)))
    }

    @Test func withoutASessionTheToolsSaySo() async throws {
        let tools = DebugTools(controller: FakeDebugger(), root: "/repo", isSandbox: false)
        let state = try await tool("debug_state", tools).call(.object([:]))
        #expect(state.isError && state.content == "There is no debug session.")
    }
}

/// The tools on a real session: a Go program under Delve on this Mac, driven as an agent would.
@Suite(.serialized) struct LiveDebugToolsTests {
    /// A controller over one `DebugSession`, as the app's debug panel is, cut down.
    actor SessionController: DebugController {
        let configuration: DebugConfiguration
        var session: DebugSession?
        var state = DebugStatus.State.starting
        var stops = 0
        var thread: Int?
        var marks: [String: [Int]] = [:]

        init(_ configuration: DebugConfiguration) { self.configuration = configuration }

        func configurations() async -> [String] { [configuration.name] }

        func start(_ target: DebugTarget) async throws -> String {
            let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: marks)
            self.session = session
            state = .running
            Task { for await event in session.events { self.handle(event) } }
            return configuration.name
        }

        private func handle(_ event: DAPEvent) {
            switch event.name {
            case "stopped":
                thread = event.body["threadId"]?.numberValue.map(Int.init)
                state = .stopped(reason: event.body["reason"]?.stringValue ?? "")
                stops += 1
            case "continued": state = .running
            case "terminated": state = .ended
            default: break
            }
        }

        func status(_ name: String?) async -> DebugStatus? {
            session == nil ? nil : DebugStatus(name: configuration.name, state: state, stops: stops)
        }

        func snapshot(_ name: String?) async -> DebugSnapshot? {
            guard let status = await status(name) else { return nil }
            guard case .stopped = state, let session, let thread else { return DebugSnapshot(status: status) }
            let frames = try? await session.stackTrace(thread: thread)
            var scopes: [DebugScopeValues] = []
            if let top = frames?.first {
                for scope in (try? await session.scopes(frame: top.id)) ?? [] where !scope.expensive {
                    scopes.append(DebugScopeValues(name: scope.name, variables: (try? await session.variables(scope.reference)) ?? []))
                }
            }
            return DebugSnapshot(status: status, thread: thread, frames: frames ?? [], scopes: scopes)
        }

        func breakpoints() async -> [String: [Int]] { marks }
        func setBreakpoint(_ path: String, line: Int, enabled: Bool) async { marks[path] = enabled ? [line] : nil }

        func step(_ step: DebugSession.Step, session name: String?) async throws {
            let before = stops
            try await session?.step(step, thread: thread ?? 1)
            if stops == before { state = .running }
        }

        func evaluate(_ expression: String, session name: String?) async throws -> String {
            guard let session, let thread else { return "" }
            return try await session.evaluate(expression, frame: try await session.stackTrace(thread: thread).first?.id)
        }

        func stop(_ name: String?) async { await session?.stop() }
    }

    @Test(.enabled(if: LiveDebugTests.hasDelve), .timeLimit(.minutes(2)))
    func anAgentStopsStepsAndLooks() async throws {
        let folder = try LiveDebugTests.goProgram()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let real = String(cString: realpath(path, nil))
        let controller = SessionController(DebugConfiguration(name: "Go", type: "go", request: "launch", arguments: .object(["program": .string(path)]), workspace: path))
        let tools = DebugTools(controller: controller, root: real, isSandbox: false)
        func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> ToolResult {
            try await #require(tools.all.first { $0.spec.name == name }).call(.object(arguments))
        }

        _ = try await call("set_breakpoint", ["path": .string("main.go"), "line": .number(7)])
        let stopped = try await call("start_debugging", ["name": .string("Go"), "wait_seconds": .number(60)])
        #expect(stopped.content.contains("stopped: breakpoint"), "\(stopped.content)")
        #expect(stopped.content.contains("main.main — \(real)/main.go:7"), "\(stopped.content)")

        let stepped = try await call("debug_step", ["action": .string("next")])
        #expect(stepped.content.contains("main.go:8"), "\(stepped.content)")
        #expect(stepped.content.contains("count (int) = 3"), "\(stepped.content)")

        let value = try await call("debug_evaluate", ["expression": .string("count * 2")])
        #expect(value.content == "6")

        let ended = try await call("debug_step", ["action": .string("continue")])
        #expect(ended.content.contains("ended"), "\(ended.content)")
        _ = try await call("stop_debugging", [:])
    }
}
