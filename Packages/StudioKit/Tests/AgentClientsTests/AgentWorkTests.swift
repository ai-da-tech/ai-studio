import AgentKit
import Environments
import Foundation
import Testing
@testable import AgentClients

/// Subagents, workflows and background commands, read from each engine's events as they came in real runs
/// (Claude Code 2.1.341, claude-agent-acp 0.117.1, Codex 0.174.0's schema).
@Suite struct AgentWorkTests {
    private func json(_ text: String) -> JSONValue { try! JSONValue(json: Data(text.utf8)) }

    @Test func serversAndWatchersRunUntilStoppedBuildsAndTestsEnd() {
        for command in ["npm run dev", "pnpm start", "yarn dev --port 3000", "npx vite", "python3 -m http.server 8000",
                        "docker compose up", "kubectl port-forward svc/api 8080:80", "tail -f /tmp/app.log",
                        "swift build --watch", "flutter run -d macos", "uvicorn app:main --reload"] {
            #expect(AgentWork.runsUntilStopped(command), "\(command)")
        }
        for command in ["bash scripts/publish-release.sh 0.6.17", "npm run build", "swift test", "xcodebuild -scheme AIStudio build",
                        "docker compose up -d", "npm test", "make release", "git push origin main", "sleep 60"] {
            #expect(!AgentWork.runsUntilStopped(command), "\(command)")
        }
    }

    @Test func claudesBackgroundSubagentFromStartToItsAnswer() {
        var reader = ClaudeWorkReader()
        var events: [AgentWorkEvent] = []
        let lines = [
            #"{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","id":"toolu_A","name":"Agent","input":{"description":"List files","prompt":"Run ls and count","subagent_type":"general-purpose"}}]}}"#,
            #"{"type":"system","subtype":"task_started","task_id":"a2c","tool_use_id":"toolu_A","description":"List files","subagent_type":"general-purpose","is_backgrounded":true,"task_type":"local_agent","prompt":"Run ls and count"}"#,
            #"{"type":"user","parent_tool_use_id":null,"message":{"content":[{"type":"tool_result","tool_use_id":"toolu_A","content":[{"type":"text","text":"Async agent launched successfully."}]}]},"tool_use_result":{"isAsync":true,"status":"async_launched"}}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"a2c","tool_use_id":"toolu_A","description":"Running Count entries","usage":{"total_tokens":25565,"tool_uses":1,"duration_ms":1397},"last_tool_name":"Bash"}"#,
            #"{"type":"assistant","parent_tool_use_id":"toolu_A","message":{"content":[{"type":"tool_use","id":"toolu_B","name":"Bash","input":{"command":"ls -1 | wc -l","description":"Count entries"}}]}}"#,
            #"{"type":"system","subtype":"task_updated","task_id":"a2c","patch":{"status":"completed"}}"#,
            #"{"type":"system","subtype":"task_notification","task_id":"a2c","tool_use_id":"toolu_A","status":"completed","summary":"The folder holds 138 entries."}"#,
        ]
        for line in lines { events += reader.events(from: json(line)) }
        #expect(events == [
            .started(AgentWork(id: "toolu_A", kind: .subagent, title: "List files", prompt: "Run ls and count", agentType: "general-purpose")),
            .started(AgentWork(id: "toolu_A", kind: .subagent, title: "List files", prompt: "Run ls and count", agentType: "general-purpose")),
            .activity(id: "toolu_A", "Running Count entries"),
            .spent(id: "toolu_A", tokens: 25565, tools: 1),
            .step(id: "toolu_A", "Bash Count entries"),
            .ended(id: "toolu_A", .completed, report: "The folder holds 138 entries."),
        ])
    }

    @Test func aSubagentWithinTheTurnAnswersInItsResult() {
        var reader = ClaudeWorkReader()
        _ = reader.events(from: json(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Agent","input":{"description":"Review","prompt":"Look"}}]}}"#))
        let ended = reader.events(from: json(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"Two bugs."}]}}"#))
        #expect(ended == [.ended(id: "t1", .completed, report: "Two bugs.")])
        // A notification after it adds nothing.
        #expect(reader.events(from: json(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"again"}]}}"#)).isEmpty)
    }

    @Test func aWorkflowRunsOnPastTheResultThatSaysItStarted() {
        var reader = ClaudeWorkReader()
        _ = reader.events(from: json(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"w1","name":"Workflow","input":{"description":"Review all","script":"run"}}]}}"#))
        // Its result, without isAsync, only says it began.
        #expect(reader.events(from: json(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"w1","content":"Workflow started."}]}}"#)).isEmpty)
        let step = reader.events(from: json(#"{"type":"assistant","parent_tool_use_id":"w1","message":{"content":[{"type":"tool_use","id":"x","name":"Read","input":{"file_path":"/a.swift"}}]}}"#))
        #expect(step.count == 1)
        var acp = ACPWorkReader()
        _ = acp.events(from: json(#"{"sessionUpdate":"tool_call","toolCallId":"W","title":"Workflow","status":"pending","_meta":{"claudeCode":{"toolName":"Workflow"}},"rawInput":{"description":"Review all"}}"#))
        let launched = acp.events(from: json(#"{"sessionUpdate":"tool_call_update","toolCallId":"W","status":"completed","_meta":{"claudeCode":{"toolName":"Workflow"}},"content":[{"type":"content","content":{"type":"text","text":"Workflow started"}}]}"#))
        #expect(!launched.contains { if case .ended = $0 { true } else { false } })
    }

    @Test func aBackgroundCommandIsWorkToo() {
        var reader = ClaudeWorkReader()
        let started = reader.events(from: json(#"{"type":"system","subtype":"task_started","task_id":"bep","tool_use_id":"toolu_S","description":"Sleep for 3 seconds","is_backgrounded":true,"task_type":"local_bash"}"#))
        #expect(started == [.started(AgentWork(id: "toolu_S", kind: .command, title: "Sleep for 3 seconds"))])
        let killed = reader.events(from: json(#"{"type":"system","subtype":"task_updated","task_id":"bep","patch":{"status":"killed"}}"#))
        #expect(killed == [.ended(id: "toolu_S", .stopped, report: nil)])
    }

    @Test func acpSubagentLaunchedInTheBackgroundEndsWithItsHandBack() {
        var reader = ACPWorkReader()
        var events: [AgentWorkEvent] = []
        let updates = [
            #"{"sessionUpdate":"tool_call","toolCallId":"A","title":"Task","status":"pending","_meta":{"claudeCode":{"toolName":"Agent"}},"rawInput":{}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"A","_meta":{"claudeCode":{"toolName":"Agent"}},"rawInput":{"description":"List files","prompt":"Run ls","subagent_type":"general-purpose"}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"A","_meta":{"claudeCode":{"toolName":"Agent","toolResponse":{"isAsync":true,"status":"async_launched","resolvedModel":"claude-haiku-5-5"}}}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"A","status":"completed","_meta":{"claudeCode":{"toolName":"Agent"}},"content":[{"type":"content","content":{"type":"text","text":"Async agent launched"}}]}"#,
            #"{"sessionUpdate":"tool_call","toolCallId":"B","title":"ls","status":"pending","kind":"execute","_meta":{"claudeCode":{"toolName":"Bash","parentToolUseId":"A"}},"rawInput":{"command":"ls -A1","description":"List entries"}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"B","status":"completed","_meta":{"claudeCode":{"toolName":"Bash","parentToolUseId":"A"}}}"#,
            #"{"sessionUpdate":"tool_call","toolCallId":"C","title":"SubagentHandback","status":"pending","_meta":{"claudeCode":{"toolName":"SubagentHandback","parentToolUseId":"A"}},"rawInput":{"message":"Count: 140 entries"}}"#,
        ]
        for update in updates { events += reader.events(from: json(update)) }
        #expect(events.first == .started(AgentWork(id: "A", kind: .subagent, title: "Agent")))
        #expect(events.contains(.started(AgentWork(id: "A", kind: .subagent, title: "List files", prompt: "Run ls", agentType: "general-purpose"))))
        #expect(events.contains(.started(AgentWork(id: "A", kind: .subagent, title: "List files", prompt: "Run ls", agentType: "general-purpose", model: "claude-haiku-5-5"))))
        #expect(events.filter { if case .step = $0 { true } else { false } } == [.step(id: "A", "Bash List entries")])
        #expect(events.last == .ended(id: "A", .completed, report: "Count: 140 entries"))
        #expect(events.filter { if case .ended = $0 { true } else { false } }.count == 1)
    }

    @Test func codexSubagentAsCodex0174TellsIt() {
        var reader = CodexWorkReader()
        let started = #"{"type":"subAgentActivity","model":"gpt-6.3-astra","id":"call_1","kind":"started","agentThreadId":"t2","agentPath":"/root/listing"}"#
        #expect(reader.events(fromItem: json(started)) == [.started(AgentWork(id: "t2", kind: .subagent, title: "listing", model: "gpt-6.3-astra"))])
        #expect(reader.events(fromItem: json(started)).isEmpty)
        #expect(reader.isSubagentThread("t2"))
        #expect(reader.events(inThread: "t2", item: json(#"{"type":"commandExecution","command":"/bin/zsh -lc 'ls | wc -l'","status":"inProgress"}"#), completed: false)
                == [.step(id: "t2", "Bash ls | wc -l")])
        #expect(reader.events(inThread: "other", item: json(#"{"type":"commandExecution","command":"x"}"#), completed: false).isEmpty)
        #expect(reader.events(inThread: "t2", item: json(#"{"type":"agentMessage","text":"`ls` listed 146 entries.","phase":"final_answer"}"#), completed: true)
                == [.activity(id: "t2", "`ls` listed 146 entries.")])
        let done = #"{"type":"subAgentActivity","kind":"completed","agentThreadId":"t2","agentPath":"/root/listing"}"#
        #expect(reader.events(fromItem: json(done)) == [.ended(id: "t2", .completed, report: "`ls` listed 146 entries.")])
        #expect(reader.events(fromItem: json(done)).isEmpty)
    }

    @Test func codexCollabCallsAsTheSchemaHasThem() {
        var reader = CodexWorkReader()
        let spawn = #"{"type":"collabAgentToolCall","id":"c1","tool":"spawnAgent","senderThreadId":"main","receiverThreadIds":["t2"],"prompt":"Check the tests\nthen report","model":"gpt-6","status":"completed","agentsStates":{"t2":{"status":"running"}}}"#
        #expect(reader.events(fromItem: json(spawn)) == [.started(AgentWork(id: "t2", kind: .subagent, title: "Check the tests", prompt: "Check the tests\nthen report", model: "gpt-6"))])
        let wait = #"{"type":"collabAgentToolCall","id":"c2","tool":"wait","senderThreadId":"main","receiverThreadIds":["t2"],"status":"completed","agentsStates":{"t2":{"status":"completed","message":"All 40 pass."}}}"#
        #expect(reader.events(fromItem: json(wait)) == [.ended(id: "t2", .completed, report: "All 40 pass.")])
        #expect(reader.events(fromItem: json(wait)).isEmpty)
        var exec = CodexWorkReader()
        let execSpawn = #"{"type":"collab_tool_call","tool":"spawn_agent","receiver_thread_ids":["t9"],"prompt":"Lint","agents_states":{"t9":{"status":"errored","message":"no linter"}}}"#
        #expect(exec.events(fromItem: json(execSpawn)) == [.started(AgentWork(id: "t9", kind: .subagent, title: "Lint", prompt: "Lint")), .ended(id: "t9", .failed, report: "no linter")])
    }
}

/// `steer` is found through the protocol, as the app calls it: an implementation that isn't `async throws` lost to
/// the protocol's default, which takes nothing (found live, 2026-12-16).
@Test func steeringGoesThroughTheProtocolToTheSession() async throws {
    let session: any CodingAgentSession = try ClaudeCodeSession(launch: LocalHost().launch("cat > /dev/null", in: "/tmp"))
    #expect(try await session.steer("more") == false)
    _ = try await session.prompt("work")
    #expect(try await session.steer("more"))
    await session.close()
}
