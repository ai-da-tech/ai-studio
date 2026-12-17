import AgentKit
import Foundation
import Testing
@testable import AgentClients

/// A workflow's phases and agents as Claude Code tells them — in `claude -p`'s stream, and on disk for ACP, whose
/// adapter tells nothing of them (Claude Code 2.1.341 and claude-agent-acp 0.117.1, a two-phase probe, 2026-12-17).
@Suite struct WorkflowProgressTests {
    private func json(_ text: String) -> JSONValue { try! JSONValue(json: Data(text.utf8)) }

    /// The probe's stream, as `claude -p --output-format stream-json` gave it, trimmed.
    static let stream = [
            #"{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","name":"Workflow","input":{"script":"export const meta = { name: \"probe-flow\", description: \"Probe: two tiny agents in two phases\", phases: [{ title: \"Look\" }, { title: \"Say\" }] }\nphase(\"Look\")\nconst a = await agent(\"Run the shell command: ls | wc -l. Reply with the number only.\", { label: \"count\", phase: \"Look\", model: \"haiku\" })\nphase(\"Say\")\nconst b = await agent(\"Reply with the word hello.\", { label: \"greet\", phase: \"Say\", model: \"haiku\" })\nreturn { a, b }"},"caller":{"type":"direct"}}]}}"#,
            #"{"type":"system","subtype":"task_started","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Probe: two tiny agents in two phases","task_type":"local_workflow","workflow_name":"probe-flow"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","content":"Workflow launched in background. Task ID: ww5zyhhu4"}]}}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Look: count","usage":{"total_tokens":0,"tool_uses":0,"duration_ms":30},"last_tool_name":"count","summary":"Probe: two tiny agents in two phases","workflow_progress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseIndex":1,"phaseTitle":"Look","agentId":"af2870d8432607aeb","model":"claude-haiku-5-5","state":"start","startedAt":1797506122544,"queuedAt":1797506122543,"attempt":1,"promptPreview":"Run the shell command: ls | wc -l. Reply with the number only.","promptFramed":true,"lastProgressAt":1797506122544}]}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Look: count","usage":{"total_tokens":15218,"tool_uses":1,"duration_ms":1430},"last_tool_name":"count","summary":"Probe: two tiny agents in two phases","workflow_agent_tool_calls":[{"index":1,"toolCalls":1}]}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Look: count","usage":{"total_tokens":16139,"tool_uses":1,"duration_ms":3355},"last_tool_name":"count","summary":"Probe: two tiny agents in two phases","workflow_agent_tool_calls":[{"index":1,"toolCalls":1}]}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Look: count","usage":{"total_tokens":16139,"tool_uses":1,"duration_ms":3374},"last_tool_name":"count","summary":"Probe: two tiny agents in two phases","workflow_progress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseIndex":1,"phaseTitle":"Look","agentId":"af2870d8432607aeb","model":"claude-haiku-5-5","state":"done","startedAt":1797506122544,"queuedAt":1797506122543,"attempt":1,"lastToolName":"Bash","lastToolSummary":"ls | wc -l","promptPreview":"Run the shell command: ls | wc -l. Reply with the number only.","promptFramed":true,"lastProgressAt":1797506125899,"tokens":16139,"toolCalls":1,"durationMs":3355,"resultPreview":"4"}]}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Say: greet","usage":{"total_tokens":16139,"tool_uses":1,"duration_ms":3391},"last_tool_name":"greet","summary":"Probe: two tiny agents in two phases","workflow_progress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseIndex":1,"phaseTitle":"Look","agentId":"af2870d8432607aeb","model":"claude-haiku-5-5","state":"done","startedAt":1797506122544,"queuedAt":1797506122543,"attempt":1,"lastToolName":"Bash","lastToolSummary":"ls | wc -l","promptPreview":"Run the shell command: ls | wc -l. Reply with the number only.","promptFramed":true,"lastProgressAt":1797506125899,"tokens":16139,"toolCalls":1,"durationMs":3355,"resultPreview":"4"},{"type":"workflow_agent","index":2,"label":"greet","phaseIndex":2,"phaseTitle":"Say","agentId":"ae9720a0a4c19cac8","model":"claude-haiku-5-5","state":"start","startedAt":1797506125901,"queuedAt":1797506125900,"attempt":1,"promptPreview":"Reply with the word hello.","promptFramed":true,"lastProgressAt":1797506125901}]}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","description":"Say: greet","usage":{"total_tokens":31331,"tool_uses":1,"duration_ms":4655},"last_tool_name":"greet","summary":"Probe: two tiny agents in two phases","workflow_progress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseIndex":1,"phaseTitle":"Look","agentId":"af2870d8432607aeb","model":"claude-haiku-5-5","state":"done","startedAt":1797506122544,"queuedAt":1797506122543,"attempt":1,"lastToolName":"Bash","lastToolSummary":"ls | wc -l","promptPreview":"Run the shell command: ls | wc -l. Reply with the number only.","promptFramed":true,"lastProgressAt":1797506125899,"tokens":16139,"toolCalls":1,"durationMs":3355,"resultPreview":"4"},{"type":"workflow_agent","index":2,"label":"greet","phaseIndex":2,"phaseTitle":"Say","agentId":"ae9720a0a4c19cac8","model":"claude-haiku-5-5","state":"done","startedAt":1797506125901,"queuedAt":1797506125900,"attempt":1,"promptPreview":"Reply with the word hello.","promptFramed":true,"lastProgressAt":1797506127181,"tokens":15192,"toolCalls":0,"durationMs":1280,"resultPreview":"hello"}]}"#,
            #"{"type":"system","subtype":"task_updated","task_id":"ww5zyhhu4","patch":{"status":"completed","end_time":1797506127182}}"#,
            #"{"type":"system","subtype":"task_notification","task_id":"ww5zyhhu4","tool_use_id":"toolu_01AWbHuhnzoWnqdPbEbL9mir","status":"completed","summary":"Dynamic workflow \"Probe: two tiny agents in two phases\" completed","usage":{"total_tokens":31331,"tool_uses":1,"duration_ms":4643},"workflow_progress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseIndex":1,"phaseTitle":"Look","agentId":"af2870d8432607aeb","model":"claude-haiku-5-5","state":"done","startedAt":1797506122544,"queuedAt":1797506122543,"attempt":1,"lastToolName":"Bash","lastToolSummary":"ls | wc -l","promptPreview":"Run the shell command: ls | wc -l. Reply with the number only.","promptFramed":true,"lastProgressAt":1797506125899,"tokens":16139,"toolCalls":1,"durationMs":3355,"resultPreview":"4"},{"type":"workflow_agent","index":2,"label":"greet","phaseIndex":2,"phaseTitle":"Say","agentId":"ae9720a0a4c19cac8","model":"claude-haiku-5-5","state":"done","startedAt":1797506125901,"queuedAt":1797506125900,"attempt":1,"promptPreview":"Reply with the word hello.","promptFramed":true,"lastProgressAt":1797506127181,"tokens":15192,"toolCalls":0,"durationMs":1280,"resultPreview":"hello"}],"workflow_progress_omitted":0}"#,
    ]

    @Test func theStreamTellsEachPhaseAndAgentToTheEnd() {
        var reader = ClaudeWorkReader()
        let events = Self.stream.flatMap { reader.events(from: json($0)) }
        guard case .started(let first) = events.first else { Issue.record("no start"); return }
        // Named from its script's meta at once, not "Workflow".
        #expect(first.title == "Probe: two tiny agents in two phases")
        #expect(first.kind == .workflow)
        let progress = events.compactMap { if case .workflow(_, let progress) = $0 { progress } else { nil } }
        #expect(progress.first == WorkflowProgress(phases: ["Look", "Say"]))
        let working = progress.first { $0.agents.count == 1 }
        #expect(working?.agents.first?.label == "count")
        #expect(working?.agents.first?.state == .working)
        #expect(working?.currentPhase == "Look")
        let last = progress.last
        #expect(last?.agents.map(\.label) == ["count", "greet"])
        #expect(last?.agents.map(\.state) == [.done, .done])
        #expect(last?.agents.first?.lastStep == "Bash ls | wc -l")
        #expect(last?.agents.first?.toolCalls == 1)
        #expect(last?.agents.last?.result == "hello")
        #expect(last?.agents.first?.endedAt != nil)
        guard case .ended(_, let outcome, _) = events.last else { Issue.record("no end"); return }
        #expect(outcome == .completed)
    }

    @Test func aScriptNamesItselfAndItsPhases() {
        let script = """
        export const meta = {
          name: 'colima-autostart',
          description: 'Autostart the right Colima profile before local docker Runs',
          phases: [{ title: 'Implement' }, { title: "Review" }, { title: `Fix & verify` }],
        }
        phase('Implement')
        """
        #expect(WorkflowProgress.title(ofScript: script) == "Autostart the right Colima profile before local docker Runs")
        #expect(WorkflowProgress.phases(ofScript: script) == ["Implement", "Review", "Fix & verify"])
        #expect(WorkflowProgress.title(ofScript: "export const meta = { name: \"probe\" }") == "probe")
        #expect(WorkflowProgress.title(ofScript: "await agent('x')") == nil)
    }

    @Test func overACPTheWorkflowIsNamedAndItsFolderFollowed() {
        var reader = ACPWorkReader()
        _ = reader.events(from: json(#"{"_meta":{"claudeCode":{"toolName":"Workflow"}},"toolCallId":"W","sessionUpdate":"tool_call","rawInput":{},"status":"pending","title":"Workflow","kind":"other","content":[]}"#))
        let input = reader.events(from: json(#"{"_meta":{"claudeCode":{"toolName":"Workflow"}},"toolCallId":"W","sessionUpdate":"tool_call_update","rawInput":{"script":"export const meta = { name: \"probe-flow\", description: \"Probe: two tiny agents\", phases: [{ title: \"Look\" }, { title: \"Say\" }] }"}}"#))
        #expect(input.contains { if case .started(let work) = $0 { work.title == "Probe: two tiny agents" } else { false } })
        let response = json(#"{"_meta":{"claudeCode":{"toolResponse":{"status":"async_launched","taskId":"w4","taskType":"local_workflow","workflowName":"probe-flow","runId":"wf_d3","summary":"Probe: two tiny agents in two phases","transcriptDir":"/tmp/s/subagents/workflows/wf_d3"},"toolName":"Workflow"}},"toolCallId":"W","sessionUpdate":"tool_call_update"}"#)
        let launched = reader.events(from: response)
        #expect(launched.contains { if case .started(let work) = $0 { work.title == "Probe: two tiny agents in two phases" } else { false } })
        let run = reader.launchedWorkflow(in: response)
        #expect(run?.id == "W")
        #expect(run?.folder == "/tmp/s/subagents/workflows/wf_d3")
        #expect(run?.phases == ["Look", "Say"])
        // Followed once.
        #expect(reader.launchedWorkflow(in: response) == nil)
        // Its call's completion only says it launched: it isn't over.
        let completed = reader.events(from: json(#"{"_meta":{"claudeCode":{"toolName":"Workflow"}},"toolCallId":"W","sessionUpdate":"tool_call_update","status":"completed","rawOutput":"Workflow launched in background."}"#))
        #expect(!completed.contains { if case .ended = $0 { true } else { false } })
    }

    @Test func theRunsFilesTellItsAgentsAndItsEnd() throws {
        let session = FileManager.default.temporaryDirectory.appending(path: "wf-\(UUID().uuidString)")
        let folder = session.appending(path: "subagents/workflows/wf_d3")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: session) }
        let journal = folder.appending(path: "journal.jsonl")
        try Data("""
        {"type":"launched"}
        {"type":"started","key":"v2:1","agentId":"aa1","label":"count","phase":"Look"}

        """.utf8).write(to: journal)
        try Data(#"{"agentType":"workflow-subagent","model":"claude-haiku-5-5"}"#.utf8).write(to: folder.appending(path: "agent-aa1.meta.json"))
        let transcript = folder.appending(path: "agent-aa1.jsonl")
        try Data("""
        {"type":"user","message":{"role":"user","content":"Run ls"},"timestamp":"2026-12-17T11:16:14.000Z"}
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls | wc -l"}}]},"timestamp":"2026-12-17T11:16:16.500Z"}
        {"type":"assistant","message":{"content":[{"type":"text","text":"half a li
        """.utf8).write(to: transcript)
        var reader = WorkflowJournal(folder: folder, phases: ["Look", "Say"])
        var reading = reader.read()
        #expect(reading.ended == nil)
        #expect(reading.progress.phases == ["Look", "Say"])
        #expect(reading.progress.agents.count == 1)
        let agent = try #require(reading.progress.agents.first)
        #expect(agent.label == "count")
        #expect(agent.state == .working)
        #expect(agent.model == "claude-haiku-5-5")
        #expect(agent.lastStep == "Bash ls | wc -l")
        #expect(agent.toolCalls == 1)
        #expect(agent.lastNewsAt == WorkflowJournal.timestamp("2026-12-17T11:16:16.500Z"))
        // Read again: nothing counted twice.
        reading = reader.read()
        #expect(reading.progress.agents.first?.toolCalls == 1)

        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        handle.write(Data(#"{"type":"result","key":"v2:1","agentId":"aa1","result":"3"}"#.utf8 + [10]))
        handle.write(Data(#"{"type":"started","key":"v2:2","agentId":"ab2","label":"greet","phase":"Say"}"#.utf8 + [10]))
        try handle.close()
        reading = reader.read()
        #expect(reading.progress.agents.map(\.state) == [.done, .working])
        #expect(reading.progress.agents.first?.result == "3")
        #expect(reading.progress.currentPhase == "Say")

        // Killed: its record says so, and the agent at work stopped with it.
        try FileManager.default.createDirectory(at: session.appending(path: "workflows"), withIntermediateDirectories: true)
        try Data(#"{"runId":"wf_d3","status":"killed","error":"Error: Workflow aborted","summary":"Probe","workflowProgress":[{"type":"workflow_phase","index":1,"title":"Look"},{"type":"workflow_phase","index":2,"title":"Say"},{"type":"workflow_agent","index":1,"label":"count","phaseTitle":"Look","state":"done","resultPreview":"3"},{"type":"workflow_agent","index":2,"label":"greet","phaseTitle":"Say","state":"start"}]}"#.utf8)
            .write(to: session.appending(path: "workflows/wf_d3.json"))
        reading = reader.read()
        #expect(reading.ended == .stopped)
        #expect(reading.progress.agents.map(\.state) == [.done, .stopped])
        #expect(reading.report?.contains("Workflow aborted") == true)
    }
}
