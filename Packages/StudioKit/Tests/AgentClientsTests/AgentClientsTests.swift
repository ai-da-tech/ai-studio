@testable import AgentClients
import AgentKit
import Environments
import Foundation
import Testing

@Suite struct ExternalAgentSessionTests {
    @Test @MainActor func pendingApprovalsShareTheLastPaidCall() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let key = "PaidCalls.test"
        let pending = (0..<2).filter { _ in defaults.integer(forKey: key) < 1 }
        let accepted = pending.map { _ in AgentPolicy.recordPaidCall(key: key, limit: 1, defaults: defaults) }
        #expect(accepted == [true, false])
        #expect(defaults.integer(forKey: key) == 1)
        #expect(AgentPolicy.recordPaidCall(key: key, limit: 0, defaults: defaults))
        #expect(defaults.integer(forKey: key) == 2)
    }

    @Test func codexCompactionFollowsTheChosenWindow() {
        #expect(CodexSession.compactOption(nil).isEmpty)
        #expect(CodexSession.compactOption(0).isEmpty)
        for thread: String? in [nil, "resume-id"] {
            let command = CodexSession.command(prompt: "go", thread: thread, skipApprovals: false, compactWindow: 100_000)
            #expect(command.contains(" -c model_auto_compact_token_limit=100000 "))
        }
    }

    static let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fake_acp_agent.py").path(percentEncoded: false)

    /// The fake agent able to continue a session by `way` (resume, load, or not at all).
    func continuing(_ way: String) async throws -> ExternalAgentSession {
        let host = LocalHost()
        let session = try ExternalAgentSession(
            name: "Fake", launch: host.launch("env FAKE_CONTINUE=\(way) python3 -u '\(Self.script)'", in: "/tmp"), host: host, folder: "/tmp"
        ) { _ in nil }
        try await session.connect()
        return session
    }

    /// A session Stop closed is taken up in the agent's next process: by `session/resume` where the agent has it,
    /// else `session/load`, whose replayed history doesn't count as a new turn; an agent with neither can't.
    @Test func aClosedSessionIsContinuedTheWayTheAgentCan() async throws {
        for way in ["resume", "load"] {
            let session = try await continuing(way)
            #expect(await session.canContinue)
            try await session.continueSession("sess_9")
            #expect(await session.sessionID == "sess_9")
            // The agent says which method took it up, as the mode it reports.
            #expect(await session.configOptions.first?.currentValue == "session/\(way)")
            await session.close()
        }
        let unable = try await continuing("")
        #expect(await !unable.canContinue)
        await #expect(throws: (any Error).self) { try await unable.continueSession("sess_9") }
        await unable.close()
    }

    func session(in folder: String, allow: Bool) throws -> ExternalAgentSession {
        let host = LocalHost()
        return try ExternalAgentSession(
            name: "Fake", launch: host.launch("python3 -u '\(Self.script)'", in: folder), host: host, folder: folder
        ) { request in
            #expect(request.title == "Run echo")
            #expect(request.detail.contains("echo hi"))
            return allow ? request.options.first { $0.kind == "allow_once" }?.id : nil
        }
    }

    func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "acp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "one\ntwo\nthree\n".write(to: url.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        return url.path(percentEncoded: false)
    }

    @Test func aCallToAIStudiosOwnToolIsKnownBeforeItIsAsked() {
        let options: [AgentPermissionRequest.Option] = [.init(id: "yes", name: "Allow", kind: "allow_once")]
        #expect(AgentPermissionRequest(title: "ai-studio: hand_off", kind: "other", detail: "", options: options, toolName: "mcp__ai-studio__hand_off").callsAIStudio)
        #expect(!AgentPermissionRequest(title: "figma: use_figma", kind: "other", detail: "", options: options, toolName: "mcp__figma__use_figma").callsAIStudio)
        #expect(!AgentPermissionRequest(title: "ai-studio: hand_off", kind: "other", detail: "", options: options).callsAIStudio)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentAgentsReleaseRunningTerminals() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let fixture = ExternalAgentSessionTests()
                    let path = try fixture.folder()
                    defer { try? FileManager.default.removeItem(atPath: path) }
                    let agent = try fixture.session(in: path, allow: true)
                    try await agent.connect()
                    try await agent.startSession()
                    var message = ""
                    for await event in try await agent.prompt("release-running-terminal") {
                        if case .message(let text) = event { message += text }
                    }
                    await agent.close()
                    #expect(message == "143")
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func terminalOutputRespectsUTF8ByteLimit() {
        let text = String(repeating: "🚀", count: 600) + "конец"
        let tail = ExternalAgentSession.outputTail(text, limit: 1000)
        #expect(tail.utf8.count <= 1000)
        #expect(text.hasSuffix(tail))
        #expect(tail.hasSuffix("конец"))
    }

    @Test func aTurnUsesFilesPermissionAndATerminal() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let agent = try session(in: folder, allow: true)
        try await agent.connect()
        #expect(await agent.agentInfo == "Fake Agent 1.0")
        #expect(await agent.authMethods.map(\.id) == ["api-key"])
        try await agent.authenticate("api-key")
        try await agent.startSession()
        var message = ""
        var updates: [AgentUpdate] = []
        for await update in try await agent.prompt("hello") {
            updates.append(update)
            if case .message(let text) = update { message += text }
        }
        #expect(message == "line2=two; permission=yes; ran=from terminal / 0")
        #expect(updates.contains(.thought("thinking")))
        #expect(updates.contains(.plan(["[in_progress] read"])))
        #expect(updates.contains(.tool(id: "t1", title: "Read notes.txt", kind: "read", status: "in_progress")))
        #expect(updates.last == .finished("end_turn"))
        // The command in full, what it printed through our terminal, and the file written as a diff.
        let details = updates.compactMap { update -> (String, String?, String?, [FileChange])? in
            if case .toolDetail(let id, let input, let output, let changes) = update { return (id, input, output, changes) }
            return nil
        }
        #expect(details.contains { $0.0 == "t2" && $0.1 == "echo 'from terminal'" })
        #expect(details.contains { $0.0 == "t2" && $0.2?.contains("from terminal") == true })
        #expect(details.contains { $0.0 == "t3" && $0.3 == [FileChange(path: folder + "/answer.txt", oldText: nil, newText: "answered: hello")] })
        #expect(try String(contentsOfFile: folder + "/answer.txt", encoding: .utf8) == "answered: hello")
        await agent.close()
    }

    /// Background work the agent started comes back after its turn ended: that turn of the agent's own is given to
    /// `onUnprompted`, ended by its cost, rather than dropped for want of a prompt.
    @Test(.timeLimit(.minutes(1))) func aTurnTheAgentTakesByItselfIsShown() async throws {
        let host = LocalHost()
        let agent = try ExternalAgentSession(name: "Fake", launch: host.launch("python3 -u '\(Self.script)'", in: "/tmp"), host: host, folder: "/tmp") { _ in nil }
        let (turns, delivered) = AsyncStream.makeStream(of: AsyncStream<AgentUpdate>.self)
        await agent.onUnprompted { delivered.yield($0) }
        try await agent.connect()
        try await agent.startSession()
        var first: [AgentUpdate] = []
        for await update in try await agent.prompt("background") { first.append(update) }
        #expect(first.contains(.background(id: "b1")))
        #expect(first.firstIndex(of: .background(id: "b1"))! > first.firstIndex { if case .tool(id: "b1", _, _, _) = $0 { true } else { false } }!)
        #expect(first.last == .finished("end_turn"))
        var later: [AgentUpdate] = []
        for await turn in turns {
            for await update in turn { later.append(update) }
            break
        }
        #expect(later.contains(.message("finished")))
        #expect(later.last == .finished("end_turn"))
        await agent.close()
    }

    @Test func refusingPicksTheAgentsRejectOption() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let agent = try session(in: folder, allow: false)
        try await agent.connect()
        try await agent.startSession()
        var message = ""
        for await update in try await agent.prompt("hi") {
            if case .message(let text) = update { message += text }
        }
        #expect(message == "line2=two; permission=no; ran=")
        await agent.close()
    }
}

@Suite struct AgentCatalogTests {
    let registry = """
    {"version": "1.0.0", "agents": [
      {"id": "claude-acp", "name": "Claude Agent", "version": "0.110.0", "description": "Claude",
       "distribution": {"npx": {"package": "@agentclientprotocol/claude-agent-acp@0.110.0"}}},
      {"id": "tool-npx", "name": "Npx Tool", "version": "0.71.1", "description": "Npx",
       "distribution": {"npx": {"package": "@example/tool@0.71.1", "args": ["--acp"]}}},
      {"id": "tool-bin", "name": "Binary Tool", "version": "1.60.2", "description": "Binary",
       "distribution": {"binary": {"linux-x86_64": {"archive": "https://example.com/tool.tar.bz2", "cmd": "./tool", "args": ["acp"], "sha256": "abc"}}}},
      {"id": "broken", "name": "No way to run it", "distribution": {}}
    ], "extensions": []}
    """

    @Test func parsesTheRegistry() throws {
        let agents = try AgentCatalog.parse(Data(registry.utf8))
        #expect(agents.map(\.id) == ["claude-acp", "tool-npx", "tool-bin"])
        #expect(agents[1].command(platform: "darwin-aarch64") == "env PATH=\"$HOME/.ai-studio/node/bin:$PATH\" npx -y @example/tool@0.71.1 --acp")
        #expect(agents[2].command(platform: "linux-x86_64") == "\"$HOME/.ai-studio/agents/tool-bin/1.60.2/tool\" acp")
        #expect(agents[2].command(platform: "darwin-aarch64") == nil)
        let install = try #require(agents[2].installScript(platform: "linux-x86_64"))
        #expect(install.contains("curl -fsSL -o download 'https://example.com/tool.tar.bz2'"))
        #expect(install.contains("abc  download"))
        #expect(install.contains("tar -xjf download"))
        #expect(agents[0].apiKeyVariable == "ANTHROPIC_API_KEY")
        #expect(agents[0].installScript(platform: "linux-x86_64")?.contains("npm cache add @agentclientprotocol/claude-agent-acp@0.110.0") == true)
    }

    @Test func nodeComesOnlyToASandboxOnLinux() throws {
        let agent = try #require(AgentCatalog.builtIn.first { $0.id == "codex-acp" })
        let sandbox = try #require(agent.installScript(platform: "linux-aarch64", bringingNode: true))
        #expect(sandbox.contains("https://nodejs.org/dist/latest-v24.x/SHASUMS256.txt"))
        #expect(sandbox.contains("linux-arm64[.]tar[.]gz$"))
        #expect(sandbox.contains("sha256sum -c line"))
        let mac = try #require(agent.installScript(platform: "darwin-aarch64", bringingNode: true))
        #expect(!mac.contains("nodejs.org"))
        #expect(agent.installScript(platform: "linux-x86_64")?.contains("nodejs.org") == false)
    }

    @Test func keysInASandboxArePlaceholders() throws {
        let codex = try #require(AgentCatalog.builtIn.first { $0.id == "codex-acp" })
        #expect(codex.apiKeyVariable == "OPENAI_API_KEY" && codex.apiHost == "api.openai.com")
        #expect(codex.keyPlaceholder == "ai-studio-codex-acp-key-placeholder")
    }

    @Test func platforms() {
        #expect(AgentCatalog.platform(uname: "Darwin arm64") == "darwin-aarch64")
        #expect(AgentCatalog.platform(uname: "Linux x86_64\n") == "linux-x86_64")
        #expect(AgentCatalog.platform(uname: "Linux aarch64") == "linux-aarch64")
        #expect(AgentCatalog.platform(uname: "FreeBSD amd64") == nil)
    }
}

/// Claude Code's stream-json, as `claude -p` prints it, folded into updates.
@Suite struct ClaudeCodeSessionTests {
    /// A stand-in for `claude -p`: it answers each line it reads with a scripted turn.
    static let fake = """
    import json, sys
    print(json.dumps({"type": "system", "subtype": "init", "session_id": "s1", "model": "claude-test"}), flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("type") == "control_request":
            continue
        text = message["message"]["content"][0]["text"]
        if text == "fail":
            print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": "Not logged in · Please run /login"}), flush=True)
            continue
        if text == "team":
            print(json.dumps({"type": "assistant", "parent_tool_use_id": None, "message": {"content": [{"type": "tool_use", "id": "t2", "name": "Agent", "input": {"description": "Look at the tests"}}]}}), flush=True)
            print(json.dumps({"type": "assistant", "parent_tool_use_id": "t2", "message": {"content": [{"type": "tool_use", "id": "t3", "name": "Read", "input": {"file_path": "/a/test.go"}}]}}), flush=True)
            print(json.dumps({"type": "user", "parent_tool_use_id": "t2", "message": {"content": [{"type": "tool_result", "tool_use_id": "t3", "is_error": False}]}}), flush=True)
            print(json.dumps({"type": "assistant", "parent_tool_use_id": "t2", "message": {"content": [{"type": "text", "text": "Two tests fail."}]}}), flush=True)
            print(json.dumps({"type": "user", "parent_tool_use_id": None, "message": {"content": [{"type": "tool_result", "tool_use_id": "t2", "is_error": False}]}}), flush=True)
            print(json.dumps({"type": "assistant", "parent_tool_use_id": None, "message": {"content": [{"type": "text", "text": "The subagent found two failing tests."}]}}), flush=True)
            print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "done", "stop_reason": "end_turn"}), flush=True)
            continue
        if text == "background":
            print(json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "w1", "name": "Workflow", "input": {"script": "..."}}]}}), flush=True)
            print(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "w1", "is_error": False, "content": "Workflow launched in background."}]}}), flush=True)
            print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "started", "stop_reason": "end_turn"}), flush=True)
            print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "The workflow is done."}]}}), flush=True)
            print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "done", "stop_reason": "end_turn"}), flush=True)
            continue
        print("  " + json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "git status"}}]}}), flush=True)
        print(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": False, "content": "On branch main"}]}}), flush=True)
        print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "echo: " + text}]}}), flush=True)
        print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "echo: " + text, "stop_reason": "end_turn"}), flush=True)
    """

    /// A workflow runs on after Claude's turn; the turn Claude takes when it is done comes to `onUnprompted`.
    @Test(.timeLimit(.minutes(1))) func aWorkflowsResultComesInATurnOfClaudesOwn() async throws {
        let script = FileManager.default.temporaryDirectory.appending(path: "fake-claude-\(UUID().uuidString.prefix(6)).py")
        try Self.fake.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        let session = try ClaudeCodeSession(launch: LocalHost().launch("python3 -u '\(script.path(percentEncoded: false))'", in: "/tmp"))
        let (turns, delivered) = AsyncStream.makeStream(of: AsyncStream<AgentUpdate>.self)
        await session.onUnprompted { delivered.yield($0) }
        var first: [AgentUpdate] = []
        for await update in try await session.prompt("background") { first.append(update) }
        #expect(first.contains(.background(id: "w1")))
        #expect(first.last == .finished("end_turn"))
        var later: [AgentUpdate] = []
        for await turn in turns {
            for await update in turn { later.append(update) }
            break
        }
        #expect(later == [.message("The workflow is done."), .finished("end_turn")])
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func closingFinishedSessionsReleasesEachProcess() async throws {
        let script = FileManager.default.temporaryDirectory.appending(path: "session-\(UUID()).py")
        try ("import os\n" + Self.fake.replacingOccurrences(of: "\"s1\"", with: "str(os.getpid())"))
            .write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        for _ in 0..<3 {
            let session = try ClaudeCodeSession(launch: LocalHost().launch("python3 -u '\(script.path)'", in: "/tmp"))
            for await _ in try await session.prompt("one") {}
            let id = await session.sessionID
            await session.close()
            let pid = try #require(id.flatMap { Int32($0) })
            for _ in 0..<60 where ProcessTree.isAlive(pid) {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(!ProcessTree.isAlive(pid))
        }
    }

    /// Interrupt, then write at once: the interrupted turn's tail and `result` are not the new turn's.
    @Test(.timeLimit(.minutes(1))) func anInterruptedTurnsEndDoesNotCloseTheNextOne() async throws {
        let script = FileManager.default.temporaryDirectory.appending(path: "fake-claude-\(UUID().uuidString.prefix(6)).py")
        try """
        import json, sys, time
        def out(m): print(json.dumps(m), flush=True)
        for line in sys.stdin:
            m = json.loads(line)
            if m.get("type") == "control_request":
                time.sleep(0.3)
                out({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "old", "name": "Bash", "input": {"command": "x"}}]}})
                out({"type": "result", "subtype": "success", "is_error": False, "result": "stopped", "stop_reason": "end_turn"})
                continue
            text = m["message"]["content"][0]["text"]
            if text == "first":
                continue
            time.sleep(0.2)
            out({"type": "assistant", "message": {"content": [{"type": "text", "text": "new answer"}]}})
            out({"type": "result", "subtype": "success", "is_error": False, "result": "new", "stop_reason": "end_turn"})
        """.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        let session = try ClaudeCodeSession(launch: LocalHost().launch("python3 -u '\(script.path(percentEncoded: false))'", in: "/tmp"))
        _ = try await session.prompt("first")
        try await session.cancel()
        var updates: [AgentUpdate] = []
        for await update in try await session.prompt("second") { updates.append(update) }
        #expect(updates == [.message("new answer"), .finished("end_turn")])
        await session.close()
    }

    /// A session to resume that Claude Code no longer has is told on its standard error only.
    @Test(.timeLimit(.minutes(1))) func aGoneSessionToResumeIsFound() async throws {
        let session = try ClaudeCodeSession(launch: LocalHost().launch(
            "echo 'No conversation found with session ID: abc' >&2; exit 1", in: "/tmp"))
        var updates: [AgentUpdate] = []
        for await update in try await session.prompt("one") { updates.append(update) }
        #expect(await session.resumeFailed)
        #expect(await session.sessionID == nil)
        #expect(updates.last == .finished("ended"))
    }

    @Test func turnsInOneProcess() async throws {
        let script = FileManager.default.temporaryDirectory.appending(path: "fake-claude-\(UUID().uuidString.prefix(6)).py")
        try Self.fake.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        let session = try ClaudeCodeSession(launch: LocalHost().launch("python3 -u '\(script.path(percentEncoded: false))'", in: "/tmp"))
        var first: [AgentUpdate] = []
        for await update in try await session.prompt("one") { first.append(update) }
        #expect(first == [
            .tool(id: "t1", title: "Bash git status", kind: "Bash", status: "in_progress"),
            .toolDetail(id: "t1", input: "git status", output: nil, changes: []),
            .toolDetail(id: "t1", input: nil, output: "On branch main", changes: []),
            .tool(id: "t1", title: nil, kind: nil, status: "completed"),
            .message("echo: one"),
            .finished("end_turn"),
        ])
        #expect(await session.sessionID == "s1")
        var second = ""
        for await update in try await session.prompt("two") { if case .message(let text) = update { second += text } }
        #expect(second == "echo: two")
        var team: [AgentUpdate] = []
        for await update in try await session.prompt("team") { team.append(update) }
        #expect(team == [
            .tool(id: "t2", title: "Agent Look at the tests", kind: "Agent", status: "in_progress"),
            .toolDetail(id: "t2", input: "description: Look at the tests", output: nil, changes: []),
            .tool(id: "t3", title: "↳ Read test.go", kind: "Read", status: "in_progress"),
            .toolDetail(id: "t3", input: "file_path: /a/test.go", output: nil, changes: []),
            .tool(id: "t3", title: nil, kind: nil, status: "completed"),
            .thought("Two tests fail."),
            .tool(id: "t2", title: nil, kind: nil, status: "completed"),
            .message("The subagent found two failing tests."),
            .finished("end_turn"),
        ])
        var failed: [AgentUpdate] = []
        for await update in try await session.prompt("fail") { failed.append(update) }
        #expect(failed == [.message("Not logged in · Please run /login"), .finished("error")])
        await session.close()
    }

    @Test func titles() {
        #expect(ClaudeCodeSession.title("Edit", .object(["file_path": .string("/a/b/main.go")])) == "Edit main.go")
        #expect(ClaudeCodeSession.title("TodoWrite", .object([:])) == "TodoWrite")
        #expect(ClaudeCodeSession.command(skipPermissions: true).hasSuffix("--permission-mode bypassPermissions"))
        let chosen = ClaudeCodeSession.command(skipPermissions: false, model: "opus", effort: "xhigh", resume: "4f1c-9a")
        #expect(chosen.hasSuffix(" --model opus --effort xhigh --resume 4f1c-9a"))
        // Claude's defaults, unknown values and a resume id a shell would read add nothing.
        #expect(ClaudeCodeSession.command(skipPermissions: false, model: "default", effort: "turbo", resume: "x; rm -rf ~")
            == ClaudeCodeSession.command(skipPermissions: false))
        // Compacting at the window asked for, never under Claude Code's least; the subagents' model as given.
        let environment = ClaudeCodeSession.environment(token: nil, subagentModel: "sonnet", compactWindow: 200_000)
        #expect(environment.map(\.key) == ["ENABLE_TOOL_SEARCH", "CLAUDE_CODE_SUBAGENT_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE", "CLAUDE_CODE_AUTO_COMPACT_WINDOW"])
        #expect(environment.last?.value == "200000")
        #expect(ClaudeCodeSession.environment(token: nil, subagentModel: nil, compactWindow: 50_000).map(\.key) == ["ENABLE_TOOL_SEARCH"])
        // Ultracode is a setting, with the Workflow tool allowed: `-p` asks no one.
        let ultracode = ClaudeCodeSession.command(skipPermissions: false, ultracode: true)
        #expect(ultracode.contains(#"--settings '{"showThinkingSummaries":true,"ultracode":true,"permissions":{"allow":["Workflow"]},"hooks":{"PreToolUse""#))
        #expect(!ClaudeCodeSession.command(skipPermissions: false).contains("ultracode"))
        let options = ClaudeCodeSession.options(model: "sonnet", effort: nil)
        #expect(options.map(\.currentValue) == ["sonnet", ClaudeCodeSession.defaultChoice])
    }
}

/// In a Docker Sandbox of the `claude` kit named by `CLAUDE_SANDBOX_LIVE_NAME`, its workspace at
/// `CLAUDE_SANDBOX_LIVE_FOLDER`: the real `claude -p` starts, says which session it is, and a turn ends —
/// answered when the sandbox is logged in, otherwise with Claude's own message about logging in.
@Test(.enabled(if: ProcessInfo.processInfo.environment["CLAUDE_SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(3)))
func claudeCodeInASandbox() async throws {
    let environment = ProcessInfo.processInfo.environment
    let host = SandboxHost(name: environment["CLAUDE_SANDBOX_LIVE_NAME"]!)
    let session = try ClaudeCodeSession(launch: host.launch(ClaudeCodeSession.command(skipPermissions: true), in: environment["CLAUDE_SANDBOX_LIVE_FOLDER"]!))
    var updates: [AgentUpdate] = []
    for await update in try await session.prompt("Reply with exactly: ok") { updates.append(update) }
    #expect(await session.sessionID != nil)
    guard case .finished? = updates.last else { Issue.record("no end: \(updates)"); return }
    let text = updates.compactMap { if case .message(let text) = $0 { text } else { nil } }.joined()
    print("claude answered: \(text) — \(updates.last!)")
    #expect(!text.isEmpty)
    await session.close()
}

@Suite struct CodexSessionTests {
    /// A stand-in for `codex`: a first turn starts thread t-1, a resumed one says so; "fail" fails as without login.
    static let fake = """
    #!/usr/bin/env python3
    import json, sys
    args = sys.argv[1:]
    prompt = args[-1]
    def out(event): print(("  " if event.get("type") == "item.completed" else "") + json.dumps(event), flush=True)
    if "resume" in args:
        out({"type": "thread.started", "thread_id": args[-2]})
    else:
        out({"type": "thread.started", "thread_id": "t-1"})
    out({"type": "turn.started"})
    if prompt == "fail":
        out({"type": "error", "message": "Reconnecting... 1/5 (401 Unauthorized)"})
        out({"type": "turn.failed", "error": {"message": "401 Unauthorized"}})
        sys.exit(1)
    out({"type": "item.started", "item": {"id": "i1", "type": "command_execution", "command": "go test ./...", "status": "in_progress"}})
    out({"type": "item.completed", "item": {"id": "i1", "type": "command_execution", "command": "go test ./...", "aggregated_output": "ok  example 0.1s", "exit_code": 0, "status": "completed"}})
    out({"type": "item.completed", "item": {"id": "i2", "type": "file_change", "changes": [{"path": "/w/main.go", "kind": "update"}]}})
    out({"type": "item.completed", "item": {"id": "i3", "type": "agent_message", "text": ("resumed: " if "resume" in args else "") + prompt}})
    out({"type": "turn.completed", "usage": {}})
    """

    @Test func turnsResumeTheThread() async throws {
        let script = FileManager.default.temporaryDirectory.appending(path: "fake-codex-\(UUID().uuidString.prefix(6))")
        try Self.fake.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        let session = CodexSession(host: LocalHost(), folder: "/tmp", skipApprovals: true, program: "'\(script.path(percentEncoded: false))'")
        var first: [AgentUpdate] = []
        for await update in try await session.prompt("one") { first.append(update) }
        #expect(first == [
            .tool(id: "i1", title: "shell go test ./...", kind: "shell", status: "in_progress"),
            .toolDetail(id: "i1", input: "go test ./...", output: nil, changes: []),
            .tool(id: "i1", title: "shell go test ./...", kind: "shell", status: "completed"),
            .toolDetail(id: "i1", input: "go test ./...", output: "ok  example 0.1s", changes: []),
            .tool(id: "i2", title: "edit main.go", kind: "edit", status: "completed"),
            .message("one"),
            .finished("end_turn"),
        ])
        #expect(await session.threadID == "t-1")
        var second = ""
        for await update in try await session.prompt("two") { if case .message(let text) = update { second += text } }
        #expect(second == "resumed: two")
        var failed: [AgentUpdate] = []
        for await update in try await session.prompt("fail") { failed.append(update) }
        #expect(failed == [.message("401 Unauthorized"), .finished("error")])
    }

    @Test func execUsageIsSpendNotContextSize() async throws {
        let session = CodexSession(host: LocalHost(), folder: "/tmp", skipApprovals: true)
        #expect(await session.contextTokens == nil)
        await session.handle(try JSONValue(json: Data(#"{"type":"turn.completed","usage":{"input_tokens":42000,"cached_input_tokens":1000,"output_tokens":300}}"#.utf8)))
        #expect(await session.contextTokens == nil)
    }

    @Test func commands() {
        #expect(CodexSession.command(prompt: "fix it's bug", thread: nil, skipApprovals: true)
            == "codex exec --json --skip-git-repo-check --ignore-user-config --ignore-rules --dangerously-bypass-approvals-and-sandbox 'fix it'\\''s bug' < /dev/null")
        #expect(CodexSession.command(prompt: "go on", thread: "t-1", skipApprovals: false)
            == "codex exec resume --json --skip-git-repo-check --ignore-user-config --ignore-rules --sandbox read-only 't-1' 'go on' < /dev/null")
    }
}

/// In a Docker Sandbox of the `codex` kit named by `CODEX_SANDBOX_LIVE_NAME`: the real `codex exec` runs a turn
/// that ends — answered when logged in, otherwise with the reason.
@Test(.enabled(if: ProcessInfo.processInfo.environment["CODEX_SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(3)))
func codexInASandbox() async throws {
    let environment = ProcessInfo.processInfo.environment
    let session = CodexSession(host: SandboxHost(name: environment["CODEX_SANDBOX_LIVE_NAME"]!), folder: environment["CODEX_SANDBOX_LIVE_FOLDER"]!, skipApprovals: true)
    var updates: [AgentUpdate] = []
    for await update in try await session.prompt("Reply with exactly: ok") { updates.append(update) }
    #expect(await session.threadID != nil)
    guard case .finished? = updates.last else { Issue.record("no end: \(updates)"); return }
    let text = updates.compactMap { if case .message(let text) = $0 { text } else { nil } }.joined()
    print("codex answered: \(text) — \(updates.last!)")
    #expect(!text.isEmpty)
}

/// An ACP agent installed and started in a Docker Sandbox, Node and all, as AI Studio does it:
/// `STUDIO_ACP_SANDBOX=<sandbox>:<agent id>:<folder>`; it only connects, so no key or login is needed.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACP_SANDBOX"] != nil))
struct LiveSandboxAgentTests {
    @Test(.timeLimit(.minutes(10)))
    func anAgentInstallsAndConnectsInASandbox() async throws {
        let spec = ProcessInfo.processInfo.environment["STUDIO_ACP_SANDBOX"]!.split(separator: ":", maxSplits: 2).map(String.init)
        let agent = try #require(AgentCatalog.builtIn.first { $0.id == spec[1] })
        let host = SandboxHost(name: spec[0])
        let uname = try await host.run("uname -sm", in: spec[2], timeout: .seconds(60)).output
        let platform = try #require(AgentCatalog.platform(uname: uname), "\(uname)")
        let install = try await host.run(try #require(agent.installScript(platform: platform, bringingNode: true)), in: spec[2], timeout: .seconds(600))
        #expect(install.status == 0 && install.output.contains("ready"), "\(install.output)")
        #expect(try await host.run(agent.checkScript(platform: platform), in: spec[2], timeout: .seconds(30)).output.contains("yes"))
        let command = try #require(agent.command(platform: platform))
        let session = try ExternalAgentSession(name: agent.name, launch: host.launch(command, in: spec[2]), host: host, folder: spec[2]) { _ in nil }
        try await session.connect()
        let info = await session.agentInfo, methods = await session.authMethods
        #expect(info != nil || !methods.isEmpty, "\(String(describing: info))")
        await session.close()
    }
}

@Test func anAgentsOwnBinaryComesBeforeItsNpmPackage() throws {
    let json = """
    {"agents": [{"id": "claude-acp", "name": "Claude Agent", "version": "1.0.0", "distribution": {
      "binary": {"darwin-aarch64": {"archive": "https://example.com/claude-darwin-arm64.tar.gz", "cmd": "./claude-agent-acp"}},
      "npx": {"package": "@agentclientprotocol/claude-agent-acp@1.0.0"}}}]}
    """
    let agent = try #require(try AgentCatalog.parse(Data(json.utf8)).first)
    #expect(agent.command(platform: "darwin-aarch64") == #""$HOME/.ai-studio/agents/claude-acp/1.0.0/claude-agent-acp""#)
    #expect(agent.command(platform: "linux-x86_64")?.contains("npx -y @agentclientprotocol/claude-agent-acp@1.0.0") == true)
    #expect(agent.checkScript(platform: "linux-x86_64").contains("command -v npx"))
}

/// Codex's own app-server, without Node: a stand-in speaking its protocol checks the handshake, the login with a
/// key, the thread's settings, a turn's items and both approvals, and an interrupted turn.
@Suite struct CodexAppServerSessionTests {
    @Test(arguments: [1, 2]) func boundedRoutingRetry(failures: Int) async throws {
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)' \(failures)", in: "/tmp"), folder: "/w") { _ in nil }
        try await session.connect()
        do {
            let loggedIn = try await session.isLoggedIn()
            #expect(failures == 1 && !loggedIn)
        } catch {
            #expect(failures == 2 && CodexAppServerSession.routingFailed(error))
        }
        await session.close()
    }

    @Test func resumedThreadChargesOnlyNewRequests() async throws {
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)'", in: "/tmp"), folder: "/w") { _ in nil }
        try await session.connect()
        try await session.logIn(apiKey: "sk-test")
        try await session.resumeSession("thread-1")
        var charges: [TokenUsage] = []
        for await update in try await session.prompt("usage after resume") {
            if case .usage(let usage) = update { charges.append(usage) }
        }
        await session.close()
        #expect(charges == Array(repeating: TokenUsage(input: 100, output: 5, cached: 80), count: 2))
    }

    @Test(.timeLimit(.minutes(1))) func stopBeforeTheTurnsIdInterruptsItOnceItArrives() async throws {
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)'", in: "/tmp"), folder: "/w") { _ in nil }
        try await session.connect()
        try await session.startSession()
        let stream = try await session.prompt("slow wait")
        try await session.cancel()
        var last: AgentUpdate?
        for await update in stream { last = update }
        await session.close()
        #expect(last == .finished("cancelled"))
    }

    @Test(.timeLimit(.minutes(1))) func aFailedTurnsErrorIsShownOnce() async throws {
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)'", in: "/tmp"), folder: "/w") { _ in nil }
        try await session.connect()
        try await session.startSession()
        var updates: [AgentUpdate] = []
        for await update in try await session.prompt("fail") { updates.append(update) }
        await session.close()
        #expect(updates == [.message("\nBoom"), .finished("error")])
    }

    @Test func meterHandlesMissingTotalsAndCounterResets() {
        let step = TokenUsage(input: 10, output: 2, cached: 8)
        var meter = ThreadUsageMeter()
        #expect(meter.update(total: nil, last: step) == step)
        #expect(meter.update(total: step + step, last: step) == step)
        #expect(meter.update(total: step, last: step) == step)
        var resumed = ThreadUsageMeter(resumed: true)
        #expect(resumed.update(total: step + step, last: nil) == nil)
        #expect(resumed.update(total: step + step + step, last: nil) == step)
    }

    static let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fake_codex_app_server.py").path(percentEncoded: false)

    /// A thread Codex kept goes on in a new app-server; one it no longer has is an error, so a new one is started.
    @Test func aKeptThreadGoesOn() async throws {
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)'", in: "/tmp"), folder: "/w") { _ in nil }
        try await session.connect()
        try await session.logIn(apiKey: "sk-test")
        try await session.resumeSession("thread-1")
        #expect(await session.thread == "thread-1")
        await #expect(throws: (any Error).self) { try await session.resumeSession("gone") }
        await session.close()
    }

    @Test func aTurnAsksBeforeItRunsAndChanges() async throws {
        let asked = Asked()
        let session = try CodexAppServerSession(launch: LocalHost().launch("python3 -u '\(Self.script)'", in: "/tmp"), folder: "/w") { request in
            await asked.add(request)
            // The command is allowed, the file change isn't.
            return request.kind == "execute" ? request.options.first { $0.kind == "allow_once" }?.id : nil
        }
        try await session.connect()
        #expect(await session.version == "fake_codex/0.174.0")
        #expect(try await session.isLoggedIn() == false)
        try await session.logIn(apiKey: "sk-test")
        #expect(try await session.isLoggedIn())
        try await session.startSession()
        var message = ""
        var thoughts = ""
        var tools: [String: [String]] = [:]
        var titles: [String: String] = [:]
        var plan: [String] = []
        var finished: String?
        var outputs: [String: String] = [:]
        var changes: [FileChange] = []
        for await update in try await session.prompt("fix it") {
            switch update {
            case .message(let text): message += text
            case .thought(let text): thoughts += text
            case .tool(let id, let title, _, let status):
                tools[id, default: []].append(status ?? "")
                titles[id] = title
            case .plan(let steps): plan = steps
            case .finished(let reason): finished = reason
            case .usage, .estimated, .background: break
            case .toolDetail(let id, _, let output, let changed):
                if let output { outputs[id] = output }
                changes += changed
            }
        }
        #expect(finished == "end_turn")
        // The command's output as it prints, and the file's change as its diff.
        #expect(outputs["c1"] == "PASS\n")
        #expect(changes.first?.lines.map(\.kind) == [.removed, .added])
        #expect(message.hasPrefix("command accept, file decline, "))
        #expect(message.contains(#""approvalPolicy": "untrusted""#) && message.contains(#""sandbox": "workspace-write""#) && message.contains(#""cwd": "/w""#))
        #expect(thoughts == "thinking")
        #expect(plan == ["[completed] look", "[in_progress] fix"])
        #expect(tools["c1"] == ["in_progress", "completed"] && titles["c1"] == "make test")
        #expect(tools["f1"] == ["in_progress", "failed"] && titles["f1"] == "/w/a.txt")
        let requests = await asked.requests
        #expect(requests.map(\.kind) == ["execute", "edit"])
        #expect(requests.first?.title == "make test" && requests.first?.detail.contains("runs the tests") == true)
        #expect(requests.last?.title == "Change /w/a.txt" && requests.last?.detail.contains("+new") == true)
        #expect(requests.first?.options.map(\.id) == ["accept", "acceptForSession", "decline"])

        // A turn that waits is interrupted.
        let stream = try await session.prompt("wait")
        try await Task.sleep(for: .milliseconds(300))
        try await session.cancel()
        var reason: String?
        for await update in stream { if case .finished(let value) = update { reason = value } }
        #expect(reason == "cancelled")
        await session.close()
    }

    @Test func codexComesAsOpenAIBuildsIt() throws {
        let codex = AgentCatalog.codex
        #expect(codex.command(platform: "darwin-aarch64") == "\"$HOME/.ai-studio/agents/codex/0.174.0/bin/codex\" app-server")
        let script = try #require(codex.installScript(platform: "linux-aarch64"))
        // OpenAI's whole package, with the programs Codex runs beside it; a folder of the bare binary isn't installed.
        #expect(script.contains("https://github.com/openai/codex/releases/download/rust-v0.174.0/codex-package-aarch64-unknown-linux-musl.tar.gz"))
        #expect(script.contains("9f1bb312a958178ac3e08a1cadb39a9f1a7eaa8db49de69108e53c4500a5e90a"))
        #expect(codex.checkScript(platform: "darwin-aarch64").contains("/0.174.0/bin/codex\""))
        #expect(CLIAgent.codex.installer.contains("codex-package-"))
        // A bare Codex found elsewhere gets its code-mode host beside it on start.
        let started = CLIAgent.codex.found(running: "codex app-server")
        #expect(started.contains("codex-code-mode-host-aarch64-apple-darwin.tar.gz") && started.contains("d4d09c74f279325169f886aff4d0e0640a2131ce23d6d473be8fc9ea5409f058"))
        #expect(!CLIAgent.claude.found(running: "claude -p").contains("code-mode"))
        #expect(codex.checkScript(platform: "windows-x86_64") == "echo unsupported")
        #expect(codex.apiKeyVariable == "OPENAI_API_KEY")
    }

    actor Asked {
        var requests: [AgentPermissionRequest] = []
        func add(_ request: AgentPermissionRequest) { requests.append(request) }
    }
}

@Test func everyProgramIsToldOfAIStudiosTools() throws {
    let tools = StudioToolsServer(executable: "/Applications/AI Studio.app/Contents/MacOS/AIStudio",
                                  environment: ["AI_STUDIO_TOOLS_SOCKET": "/tmp/s.sock", "AI_STUDIO_TOOLS_TOKEN": "t-1"])
    // ACP's session/new.
    let server = try #require(tools.acp.arrayValue?.first)
    #expect(server["name"]?.stringValue == "ai-studio")
    #expect(server["args"] == .array([.string("mcp"), .string("tools")]))
    #expect(server["env"]?.arrayValue?.count == 2)
    // Claude Code: its config, and the tools let through since AI Studio asks itself.
    let claude = ClaudeCodeSession.command(skipPermissions: false, tools: tools)
    #expect(claude.contains("--mcp-config '{") && claude.contains("--strict-mcp-config --allowedTools mcp__ai-studio"))
    // Only the servers given, and the read guard as Claude Code's `--settings`.
    #expect(tools.acpMeta == .object(["claudeCode": .object(["options": .object(["strictMcpConfig": .bool(true)].merging(ClaudeReadGuard.acpOptions) { $1 })])]))
    #expect(claude.contains(#""AI_STUDIO_TOOLS_TOKEN":"t-1""#))
    // Codex: config overrides.
    let codex = CodexSession.command(prompt: "hi", thread: nil, skipApprovals: false, tools: tools)
    #expect(codex.contains(#"-c 'mcp_servers.ai-studio.command="/Applications/AI Studio.app/Contents/MacOS/AIStudio"'"#))
    #expect(codex.contains(#"-c 'mcp_servers.ai-studio.args=["mcp", "tools"]'"#))
    #expect(codex.contains(#"mcp_servers.ai-studio.env={AI_STUDIO_TOOLS_SOCKET="/tmp/s.sock", AI_STUDIO_TOOLS_TOKEN="t-1"}"#))
    // Steps read as the tool, not Claude Code's long name.
    #expect(StudioToolsServer.displayName("mcp__ai-studio__create_task") == "create_task")
    #expect(StudioToolsServer.displayName("mcp__github__list_issues") == "github.list_issues")
    #expect(StudioToolsServer.displayName("Bash") == "Bash")
}

@Test func aTurnsTokensAsACPGivesThem() {
    let usage = ExternalAgentSession.usage(.object(["inputTokens": .number(100), "cachedReadTokens": .number(900), "outputTokens": .number(42)]))
    #expect(usage == TokenUsage(input: 1000, output: 42, cached: 900))
    #expect(ExternalAgentSession.usage(.object(["inputTokens": .number(1)])) == nil)
    #expect(ExternalAgentSession.usage(nil) == nil)
}

/// A new version of a binary agent while an earlier one is unpacked: the earlier one is found and starts, and
/// the new one unpacks beside its folder and is moved in whole.
@Test func anEarlierUnpackedVersionIsFoundWhileTheNewOneDownloads() throws {
    let json = """
    {"agents": [{"id": "claude-acp", "name": "Claude Agent", "version": "0.117.1", "distribution": {
      "binary": {"darwin-aarch64": {"archive": "https://example.com/a.zip", "cmd": "./claude-agent-acp"}}}}]}
    """
    let agent = try #require(try AgentCatalog.parse(Data(json.utf8)).first)
    #expect(agent.newestEarlier(of: ["0.9.0", "0.115.0", "0.117.1", "0.120.0"]) == "0.115.0")
    #expect(agent.newestEarlier(of: ["0.117.1"]) == nil)
    #expect(agent.at(version: "0.115.0").command(platform: "darwin-aarch64") == #""$HOME/.ai-studio/agents/claude-acp/0.115.0/claude-agent-acp""#)
    let install = try #require(agent.installScript(platform: "darwin-aarch64"))
    #expect(install.contains("0.117.1.partial-$$") && install.hasSuffix("mv \"$HOME/.ai-studio/agents/claude-acp/0.117.1.partial-$$\" \"$HOME/.ai-studio/agents/claude-acp/0.117.1\" && echo ready"))

    // Against a home of its own: an unpacked version, one without its command, one cut short.
    let home = FileManager.default.temporaryDirectory.appending(path: "agents-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let folder = home.appending(path: ".ai-studio/agents/claude-acp")
    for (version, withCommand) in [("0.115.0", true), ("0.116.0", false), ("0.117.1.partial-42", true)] {
        let dir = folder.appending(path: version)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if withCommand {
            let command = dir.appending(path: "claude-agent-acp")
            try Data().write(to: command)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path(percentEncoded: false))
        }
    }
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", try #require(agent.installedVersionsScript(platform: "darwin-aarch64"))]
    process.environment = ["HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin"]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    let found = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
    #expect(found == ["0.115.0"])
    #expect(process.terminationStatus == 0)
}

extension ExternalAgentSessionTests {
    @Test(arguments: [CLIAgent.cursor, .kiro, .opencode])
    func programOptionsRoundTripAgainstFixture(_ program: CLIAgent) async throws {
        let host = LocalHost()
        let path = try folder()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let command = "env FAKE_PROGRAM=\(program.rawValue) python3 -u '\(Self.script)'"
        let session = try ExternalAgentSession(name: program.name, launch: host.launch(command, in: path), host: host, folder: path) { _ in nil }
        do {
            try await session.connect()
            try await session.startSession()
            let options = await session.configOptions
            #expect(options.first?.currentValue == "one")
            try await session.setOption("model", to: "two")
            let updated = await session.configOptions
            #expect(updated.first?.currentValue == "two")
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }
}

@Test func codingProviderOverridesUseTheirOwnDefaultModel() {
    let base = AgentPolicy(provider: .openAI, model: "original", tools: .readOnly, summary: "")
    for provider in [ProviderKind.openCodeAgent, .cursorAgent, .kiroAgent] {
        let policy = base.applying(.init(provider: provider.rawValue), fallback: .openAI) { $0.rawValue }
        #expect(policy.provider == provider)
        #expect(policy.model == provider.rawValue)
        #expect(policy.source == .chat)
        #expect(!ProviderKind.models.contains(provider))
    }
}

@Test func acpAcceptsIndentedResponseAfterDiagnostic() async throws {
    struct Channel: ByteChannel {
        let input = AsyncStream<Data>.makeStream()
        var incoming: AsyncStream<Data> { input.stream }
        var diagnostics: AsyncStream<String> { AsyncStream { $0.finish() } }
        func send(_ data: Data) throws {
            input.continuation.yield(Data("shell output\n \t{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":true}\r\n".utf8))
            close()
        }
        func close() { input.continuation.finish() }
    }
    let connection = ACPConnection(channel: Channel())
    let response = try await connection.request("initialize")
    #expect(response == .bool(true))
}
