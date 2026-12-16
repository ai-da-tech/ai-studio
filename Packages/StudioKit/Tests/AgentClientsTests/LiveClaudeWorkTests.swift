import AgentKit
import Environments
import Foundation
import Synchronization
import Testing
@testable import AgentClients

/// Claude Code itself, on this Mac: a message given in the middle of a turn is answered in it, and a subagent sent
/// to the background is followed to its answer, which Claude then takes up in a turn of its own. Spends a few
/// cents of the model named in STUDIO_LIVE_CLAUDE (a path to `claude`), so only when asked.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_CLAUDE"] != nil), .timeLimit(.minutes(3)))
struct LiveClaudeWorkTests {
    let claude = ProcessInfo.processInfo.environment["STUDIO_LIVE_CLAUDE"] ?? ""
    let folder = FileManager.default.temporaryDirectory.path(percentEncoded: false)

    func session(_ tools: String) throws -> ClaudeCodeSession {
        let command = "'\(claude)' --output-format stream-json --verbose --input-format stream-json --model claude-haiku-5-5 "
            + "--allowedTools '\(tools)' --setting-sources '' --strict-mcp-config"
        return try ClaudeCodeSession(launch: LocalHost().launch(command, in: folder))
    }

    @Test func aMessageInTheMiddleOfATurnIsAnsweredInIt() async throws {
        let claude = try session("Bash(sleep:*)")
        let stream = try await claude.prompt("Run `sleep 4` with Bash, then `sleep 4` again, then answer in one short sentence.")
        var words = ""
        var finishes = 0
        var steered = false
        let start = ContinuousClock.now
        for await update in stream {
            if !steered, ContinuousClock.now - start > .seconds(5) {
                steered = try await claude.steer(Interjection.text("Also name the fruit PINEAPPLE in your answer."))
            }
            if case .tool = update, !steered, ContinuousClock.now - start > .seconds(2) {
                steered = try await claude.steer(Interjection.text("Also name the fruit PINEAPPLE in your answer."))
            }
            if case .message(let text) = update { words += text }
            if case .finished = update { finishes += 1 }
        }
        #expect(steered)
        #expect(finishes == 1)
        #expect(words.uppercased().contains("PINEAPPLE"))
        await claude.close()
    }

    @Test func aBackgroundSubagentIsFollowedToItsAnswer() async throws {
        let claude = try session("Agent,Task,Bash(ls:*)")
        let events = Mutex<[AgentWorkEvent]>([])
        let (later, delivered) = AsyncStream.makeStream(of: AsyncStream<AgentUpdate>.self)
        await claude.onWork { event in events.withLock { $0.append(event) } }
        await claude.onUnprompted { delivered.yield($0) }
        for await _ in try await claude.prompt("Start one subagent with the Agent tool, run in the background (run_in_background: true), described as 'Count files', that runs `ls` in \(folder) and reports how many entries there are. Don't wait for it: say you started it.") {}
        var answer = ""
        for await turn in later {
            for await update in turn { if case .message(let text) = update { answer += text } }
            if events.withLock({ $0.contains { if case .ended = $0 { true } else { false } } }) { break }
        }
        let seen = events.withLock { $0 }
        #expect(seen.contains { if case .started(let work) = $0 { work.title == "Count files" && work.kind == .subagent } else { false } })
        #expect(seen.contains { if case .step = $0 { true } else { false } })
        #expect(seen.contains { if case .ended(_, .completed, let report) = $0 { report?.isEmpty == false } else { false } })
        #expect(!answer.isEmpty)
        await claude.close()
    }
}

/// The same through Claude Code's ACP adapter (STUDIO_LIVE_CLAUDE_ACP, a path to `claude-agent-acp`), which queues a
/// prompt sent while one works into that turn.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_CLAUDE_ACP"] != nil), .timeLimit(.minutes(3)))
struct LiveClaudeACPWorkTests {
    let adapter = ProcessInfo.processInfo.environment["STUDIO_LIVE_CLAUDE_ACP"] ?? ""
    let folder = FileManager.default.temporaryDirectory.path(percentEncoded: false)

    func session() async throws -> ExternalAgentSession {
        let host = LocalHost()
        let session = try ExternalAgentSession(name: "Claude", launch: host.launch("env ANTHROPIC_MODEL=claude-haiku-5-5 '\(adapter)'", in: folder),
                                               host: host, folder: folder) { request in
            (request.options.first { $0.kind.hasPrefix("allow") } ?? request.options.first)?.id
        }
        try await session.connect()
        try await session.startSession()
        return session
    }

    @Test func aMessageInTheMiddleOfATurnIsAnsweredInIt() async throws {
        let agent: any CodingAgentSession = try await session()
        var words = ""
        var finishes = 0
        var steered = false
        for await update in try await agent.prompt("Run `sleep 4` with a shell command, then `sleep 4` again, then answer in one short sentence.") {
            if case .tool = update, !steered {
                steered = try await agent.steer(Interjection.text("Also name the fruit PINEAPPLE in your answer."))
            }
            if case .message(let text) = update { words += text }
            if case .finished = update { finishes += 1 }
        }
        #expect(steered)
        #expect(finishes == 1)
        #expect(words.uppercased().contains("PINEAPPLE"))
        await agent.close()
    }

    @Test func aBackgroundSubagentIsFollowedToItsAnswer() async throws {
        let agent = try await session()
        let events = Mutex<[AgentWorkEvent]>([])
        await agent.onWork { event in events.withLock { $0.append(event) } }
        for await _ in try await agent.prompt("Start one subagent with the Agent tool, described as 'Count files', that runs `ls` in \(folder) and reports how many entries there are. Then answer with the count.") {}
        // A subagent in the background hands its answer back after the turn.
        for _ in 0..<60 where !events.withLock({ $0.contains { if case .ended = $0 { true } else { false } } }) {
            try await Task.sleep(for: .seconds(1))
        }
        let seen = events.withLock { $0 }
        #expect(seen.contains { if case .started(let work) = $0 { work.title == "Count files" } else { false } })
        #expect(seen.contains { if case .ended(_, .completed, let report) = $0 { report?.isEmpty == false } else { false } })
        await agent.close()
    }
}

/// The same for Codex's app-server (STUDIO_LIVE_CODEX, a path to `codex`), logged in on this Mac: `turn/steer`, and a
/// sub-agent followed in its own thread.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_CODEX"] != nil), .timeLimit(.minutes(3)))
struct LiveCodexWorkTests {
    let codex = ProcessInfo.processInfo.environment["STUDIO_LIVE_CODEX"] ?? ""
    let folder = FileManager.default.temporaryDirectory.path(percentEncoded: false)

    func session() async throws -> CodexAppServerSession {
        let session = try CodexAppServerSession(launch: LocalHost().launch("'\(codex)' app-server", in: folder), folder: folder) { _ in "accept" }
        try await session.connect()
        try await session.startSession()
        return session
    }

    @Test func aMessageInTheMiddleOfATurnIsAnsweredInIt() async throws {
        let agent: any CodingAgentSession = try await session()
        var words = ""
        var steered = false
        var finishes = 0
        for await update in try await agent.prompt("Run `sleep 4` in the shell, then `sleep 4` again, then answer in one short sentence.") {
            if case .tool = update, !steered {
                steered = try await agent.steer(Interjection.text("Also name the fruit PINEAPPLE in your answer."))
            }
            if case .message(let text) = update { words += text }
            if case .finished = update { finishes += 1 }
        }
        #expect(steered)
        #expect(finishes == 1)
        #expect(words.uppercased().contains("PINEAPPLE"))
        await agent.close()
    }

    @Test func aSubagentIsFollowedToItsAnswer() async throws {
        let agent = try await session()
        let events = Mutex<[AgentWorkEvent]>([])
        await agent.onWork { event in events.withLock { $0.append(event) } }
        for await _ in try await agent.prompt("Spawn one sub-agent (spawn_agent) to run `ls` in the current folder and report the number of entries; wait for it, then answer with that number.") {}
        let seen = events.withLock { $0 }
        #expect(seen.contains { if case .started = $0 { true } else { false } })
        #expect(seen.contains { if case .step = $0 { true } else { false } })
        #expect(seen.contains { if case .ended(_, .completed, let report) = $0 { report?.isEmpty == false } else { false } })
        await agent.close()
    }
}
