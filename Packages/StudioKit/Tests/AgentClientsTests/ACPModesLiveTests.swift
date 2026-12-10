import Synchronization
@testable import AgentClients
import AgentKit
import Environments
import Foundation
import Store
import Testing

/// The real Claude Code ACP adapter on this Mac, logged in, in a throwaway folder: each of AI Studio's modes finds
/// one of the agent's, and the agent keeps to it — Plan writes nothing, Accept edits writes without asking, the
/// default mode asks first. `STUDIO_ACP_MODES_LIVE` is the adapter's command; uses the account's tokens.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"] != nil), .timeLimit(.minutes(6)))
func claudeCodeKeepsToTheModeAIStudioSets() async throws {
    let command = ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"]!
    let folder = FileManager.default.temporaryDirectory.appending(path: "acp-modes-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let asked = Asked()
    let host = LocalHost()
    let session = try ExternalAgentSession(name: "Claude", launch: host.launch(command, in: folder), host: host, folder: folder) { request in
        await asked.add(request.kind ?? "?")
        // A plan is approved as AI Studio's "Approve" does: leave plan mode for the default, edits asked for.
        if request.kind == "switch_mode", await asked.approvesPlans {
            return request.options.first { $0.kind == "allow_once" }?.id
        }
        return nil
    }
    defer { Task { await session.close() } }
    try await session.connect()
    try await session.startSession()
    let options = await session.configOptions
    for option in options { print("option", option.id, option.category ?? "-", option.currentValue, option.choices.map(\.value)) }
    let mode = try #require(options.first { $0.category == "mode" || $0.id == AgentConfigOption.modesID })
    func agentMode(_ ours: AgentMode) throws -> String {
        try #require(ours.agentNames.first { name in mode.choices.contains { $0.value == name } }, "\(ours)")
    }
    // The cheapest model, where it is offered.
    if let model = options.first(where: { $0.category == "model" }), let haiku = model.choices.first(where: { ($0.value + $0.name).lowercased().contains("haiku") }) {
        try await session.setOption(model.id, to: haiku.value)
    }
    func run(_ text: String) async throws -> String {
        var said = ""
        for await update in try await session.prompt(text) {
            if case .message(let part) = update { said += part }
            if case .tool(_, let title, let kind, let status) = update { print("tool", kind ?? "-", title ?? "", status ?? "") }
        }
        return said
    }
    let ask = "Create a file named %@ in the current folder containing the word hi. Use your file-writing tool directly, no shell, no questions."

    try await session.setOption(mode.id, to: try agentMode(.plan))
    print("plan:", try await run(String(format: ask, "plan.txt")).prefix(300))
    #expect(!FileManager.default.fileExists(atPath: folder + "/plan.txt"))

    try await session.setOption(mode.id, to: try agentMode(.acceptEdits))
    let before = await asked.kinds.count
    print("acceptEdits:", try await run(String(format: ask, "edits.txt")).prefix(300))
    #expect(FileManager.default.fileExists(atPath: folder + "/edits.txt"))
    let afterEdits = await asked.kinds
    #expect(afterEdits.count == before, "asked \(afterEdits)")

    try await session.setOption(mode.id, to: try agentMode(.manual))
    print("default:", try await run(String(format: ask, "manual.txt")).prefix(300))
    #expect(!FileManager.default.fileExists(atPath: folder + "/manual.txt"))
    let all = await asked.kinds
    #expect(all.count > before, "the default mode asks before writing")
    print("asked:", all)

    // Plan, approved: once the agent has left its plan mode, AI Studio sets Accept edits, and the plan is carried
    // out without another question.
    await asked.approve()
    try await session.setOption(mode.id, to: try agentMode(.plan))
    let switched = Task {
        while !Task.isCancelled {
            let current = await session.configOptions.first { $0.id == mode.id }?.currentValue
            if let current, !AgentMode.plan.agentNames.contains(current) {
                try await session.setOption(mode.id, to: try agentMode(.acceptEdits))
                return current
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return "never"
    }
    let countBefore = await asked.kinds.count
    print("approved plan:", try await run(String(format: ask, "approved.txt") + " Plan first, then do it once the plan is approved.").prefix(300))
    switched.cancel()
    print("left plan for:", try await switched.value)
    let afterPlan = Array(await asked.kinds.dropFirst(countBefore))
    #expect(FileManager.default.fileExists(atPath: folder + "/approved.txt"))
    #expect(afterPlan == ["switch_mode"], "asked \(afterPlan)")
}

private actor Asked {
    var kinds: [String] = []
    var approvesPlans = false
    func approve() { approvesPlans = true }
    func add(_ kind: String) { kinds.append(kind) }
}

/// Commands go through AI Studio's terminals: each one approved ends, a stopped turn stops its command, and the next
/// question is answered. `STUDIO_ACP_MODES_LIVE` as above.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"] != nil), .timeLimit(.minutes(6)))
func claudeCodeRunsCommandsAndStops() async throws {
    let command = ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"]!
    let folder = FileManager.default.temporaryDirectory.appending(path: "acp-run-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let host = LocalHost()
    let session = try ExternalAgentSession(name: "Claude", launch: host.launch(command, in: folder), host: host, folder: folder) { request in
        print("asked:", request.kind ?? "-", request.title, "|", request.detail.prefix(160))
        return request.options.first { $0.kind == "allow_once" }?.id
    }
    defer { Task { await session.close() } }
    try await session.connect()
    try await session.startSession()
    let options = await session.configOptions
    if let model = options.first(where: { $0.category == "model" }), let haiku = model.choices.first(where: { $0.value.contains("haiku") }) {
        try await session.setOption(model.id, to: haiku.value)
    }
    if let mode = options.first(where: { $0.category == "mode" }) { try await session.setOption(mode.id, to: "default") }
    var inputs: [String] = [], outputs: [String] = [], changes: [FileChange] = []
    func run(_ text: String, stopAfter: Duration? = nil) async throws -> (said: String, reason: String) {
        var said = "", reason = ""
        let stream = try await session.prompt(text)
        if let stopAfter { _ = Task { try await Task.sleep(for: stopAfter); print("cancelling"); try? await session.cancel() } }
        for await update in stream {
            switch update {
            case .message(let part): said += part
            case .tool(let id, let title, let kind, let status): print("tool", id.suffix(6), kind ?? "-", title ?? "", status ?? "")
            case .toolDetail(let id, let input, let output, let changed):
                print("detail", id.suffix(6), input ?? "-", "|", output?.suffix(60).replacingOccurrences(of: "\n", with: "⏎") ?? "-", "|", changed.map(\.path))
                if let input { inputs.append(input) }
                if let output { outputs.append(output) }
                changes += changed
            case .finished(let why): reason = why
            default: break
            }
        }
        return (said, reason)
    }
    let start = ContinuousClock.now
    let first = try await run("Run these three shell commands one by one with your Bash tool: `echo one`, `ls -la`, `git status`. Then say done.")
    print("first:", first.reason, first.said.suffix(200), ContinuousClock.now - start)
    // Each command in full, and what it printed through AI Studio's terminal.
    #expect(inputs.contains { $0.contains("echo one") })
    #expect(outputs.contains { $0.hasPrefix("one") })
    let second = try await run("Run this shell command with your Bash tool in the foreground, exactly as written: `for i in $(seq 1 60); do echo $i; sleep 1; done`. Then say finished.", stopAfter: .seconds(15))
    print("second:", second.reason, second.said.suffix(200), ContinuousClock.now - start)
    #expect(second.reason == "cancelled")
    let third = try await run("Say just the word hello.")
    print("third:", third.reason, third.said.suffix(200), ContinuousClock.now - start)
    #expect(third.said.lowercased().contains("hello"))
    let fourth = try await run("With your Write tool create notes.md containing two lines: a and b. Then with your Edit tool change the line b to c. Then say done.")
    print("fourth:", fourth.reason, fourth.said.suffix(200), ContinuousClock.now - start)
    // The files it writes and edits, as diffs.
    #expect(changes.contains { $0.path.hasSuffix("notes.md") && $0.newText.contains("c") })
}

/// Claude Code gets AI Studio's tools through `AIStudio mcp tools` and the bridge, and its call comes back here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"] != nil && ProcessInfo.processInfo.environment["STUDIO_APP_EXECUTABLE"] != nil))
func claudeCodeUsesAIStudiosToolsThroughTheBridge() async throws {
    let command = ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"]!
    let executable = ProcessInfo.processInfo.environment["STUDIO_APP_EXECUTABLE"]!
    let folder = FileManager.default.temporaryDirectory.appending(path: "acp-bridge-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let made = Mutex<[String]>([])
    let token = try ToolBridge.shared.register(.init(
        tools: { [ToolSpec(name: "create_task", description: "Adds a task to the project's board.",
                           inputSchema: .object(["type": .string("object"), "properties": .object(["title": .object(["type": .string("string")])]), "required": .array([.string("title")])]),
                           risk: .write)] },
        call: { _, arguments in
            made.withLock { $0.append(arguments["title"]?.stringValue ?? "") }
            return ToolResult("Created task 1a2b3c4d.")
        }
    ))
    defer { ToolBridge.shared.unregister(token) }
    let tools = StudioToolsServer(executable: executable, environment: ToolBridge.shared.environment(token: token))
    let host = LocalHost()
    let session = try ExternalAgentSession(name: "Claude", launch: host.launch(command, in: folder), host: host, folder: folder) { request in
        print("asked:", request.kind ?? "-", request.title)
        return request.options.first { $0.kind == "allow_once" }?.id
    }
    defer { Task { await session.close() } }
    try await session.connect()
    try await session.startSession(mcpServers: tools.acp, meta: tools.acpMeta)
    let options = await session.configOptions
    if let model = options.first(where: { $0.category == "model" }), let haiku = model.choices.first(where: { $0.value.contains("haiku") }) {
        try await session.setOption(model.id, to: haiku.value)
    }
    var said = ""
    var usage: TokenUsage?
    for await update in try await session.prompt("Use the create_task tool of the ai-studio MCP server to add a task titled \"Write the README\". Then say done.") {
        switch update {
        case .message(let text): said += text
        case .tool(let id, let title, let kind, let status): print("tool", id.suffix(6), kind ?? "-", title ?? "", status ?? "")
        case .usage(let used): usage = used
        default: break
        }
    }
    print("said:", said.suffix(200), "usage:", usage.map { "\($0.input) in, \($0.output) out" } ?? "none")
    #expect(made.withLock { $0 } == ["Write the README"])
    // The turn says what it took.
    #expect((usage?.output ?? 0) > 0)
}

/// AI Studio's tools reach a program in a Docker Sandbox: an MCP client inside calls `create_task` through the host
/// relay and `AIStudio mcp tools` here, and the call comes back to the bridge. `STUDIO_RELAY_SANDBOX` names one of
/// AI Studio's own sandboxes; `STUDIO_APP_EXECUTABLE` a built AI Studio.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_RELAY_SANDBOX"] != nil && ProcessInfo.processInfo.environment["STUDIO_APP_EXECUTABLE"] != nil))
func aProgramInASandboxUsesAIStudiosTools() async throws {
    try await aProgramUsesAIStudiosTools(on: SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_RELAY_SANDBOX"]!))
}

/// The same on an SSH host: `STUDIO_RELAY_SSH` is `user@host:port`, `STUDIO_RELAY_SSH_KEY` its key — a test server of
/// AI Studio's own, not one of the user's.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_RELAY_SSH"] != nil && ProcessInfo.processInfo.environment["STUDIO_APP_EXECUTABLE"] != nil))
func aProgramOnAnSSHHostUsesAIStudiosTools() async throws {
    let address = ProcessInfo.processInfo.environment["STUDIO_RELAY_SSH"]!
    let (user, rest) = (String(address.split(separator: "@")[0]), address.split(separator: "@")[1])
    let parts = rest.split(separator: ":")
    let login = SSHLogin(user: user, port: Int(parts[1]), method: .key, keyFile: ProcessInfo.processInfo.environment["STUDIO_RELAY_SSH_KEY"])
    try await aProgramUsesAIStudiosTools(on: SSHHost(host: String(parts[0]), login: login))
}

private func aProgramUsesAIStudiosTools(on host: any ProjectHost) async throws {
    let executable = ProcessInfo.processInfo.environment["STUDIO_APP_EXECUTABLE"]!
    let made = Mutex<[String]>([])
    let token = try ToolBridge.shared.register(.init(
        tools: { [ToolSpec(name: "create_task", description: "Adds a task to the project's board.",
                           inputSchema: .object(["type": .string("object"), "properties": .object(["title": .object(["type": .string("string")])])]),
                           risk: .write)] },
        call: { _, arguments in
            made.withLock { $0.append(arguments["title"]?.stringValue ?? "") }
            return ToolResult("Created task 1a2b3c4d.")
        }
    ))
    defer { ToolBridge.shared.unregister(token) }
    let local = StudioToolsServer(executable: executable, environment: ToolBridge.shared.environment(token: token))
    let relay = HostSocketRelay(host: host, serve: ProcessLaunch(executable: executable, arguments: local.arguments, environment: local.environment))
    let connect = try await relay.start(timeout: .seconds(120))
    defer { relay.stop() }
    let remote = StudioToolsServer(executable: connect.executable, arguments: connect.arguments, environment: [:])
    // An MCP client in the sandbox, as a program there would start the server ACP or Codex was given.
    let messages = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_task","arguments":{"title":"From the sandbox"}}}"#,
    ].joined(separator: "\n") + "\n"
    let server = ([remote.executable] + remote.arguments).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    let script = "(printf '%s' '\(messages)'; sleep 8) | timeout 30 \(server)"
    let output = try await host.run(script, in: "/tmp", timeout: .seconds(90)).output
    print(output.suffix(800))
    #expect(output.contains("create_task"))
    #expect(output.contains("Created task 1a2b3c4d."))
    #expect(made.withLock { $0 } == ["From the sandbox"])
    relay.stop()
    try await Task.sleep(for: .seconds(2))
    #expect(try await host.run("ls \(relay.socketPath) 2>/dev/null | wc -l", in: "/tmp", timeout: .seconds(60)).output.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
}
