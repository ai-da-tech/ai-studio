import AgentKit
import Foundation
import Testing
@testable import Providers

/// The harness against real servers, for what only they can say: the larger output limit, a conversation moved
/// from one provider to another, a turn cut off while thinking, an agent without tools after one with them, and
/// reasoning kept across a tool loop. Each provider's tests run only with its key in the environment
/// (`DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`); they cost a few cents.
private let environment = ProcessInfo.processInfo.environment

private struct Note: Tool {
    let spec = ToolSpec(name: "read_note", description: "Reads the user's note by its name.", inputSchema: .object([
        "type": .string("object"),
        "properties": .object(["name": .object(["type": .string("string")])]),
        "required": .array([.string("name")]),
    ]), risk: .read)
    func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("The note says: the meeting moved to Thursday, 15:00.") }
}

/// What another provider's agent left: a call and its result, with no reasoning of the server's own.
private let earlier: [ModelMessage] = [
    .user("What does my note 'plans' say?"),
    ModelMessage(role: .assistant, parts: [.toolCall(ToolCall(id: "call_0", name: "read_note", arguments: .object(["name": .string("plans")])))]),
    ModelMessage(role: .tool, parts: [.toolResult(callID: "call_0", result: ToolResult("The note says: the meeting moved to Thursday, 15:00."))]),
    ModelMessage(role: .assistant, parts: [.text("Your note says the meeting moved to Thursday at 15:00.")]),
    .user("Read the note 'plans' once more and tell me the day only."),
]

private func run(_ backend: any ModelBackend, model: String, messages: [ModelMessage], tools: [any Tool] = [Note()],
                 maxTokens: Int = AgentLimits.defaultTokens, effort: String? = nil) async throws -> (answer: String, calls: Int) {
    var profile = AgentProfile(id: "live", displayName: "Live", systemPrompt: "Be brief. Use tools when asked to read a note.", model: model)
    profile.maxTokens = maxTokens
    profile.maxSteps = 6
    profile.effort = effort
    let runtime = AgentRuntime(backend: backend, tools: tools)
    var answer = "", calls = 0
    for try await event in runtime.run(profile, messages: messages) {
        switch event {
        case .text(let text): answer += text
        case .toolStarted: calls += 1
        default: break
        }
    }
    return (answer, calls)
}

@Suite(.enabled(if: !(environment["DEEPSEEK_API_KEY"] ?? "").isEmpty), .serialized)
struct LiveDeepSeekHarnessTests {
    let backend = OpenAICompatibleBackend(server: .deepSeek, apiKey: environment["DEEPSEEK_API_KEY"])

    @Test(arguments: ["deepseek-chat", "deepseek-reasoner"])
    func takesTheLargerOutputLimit(model: String) async throws {
        let (answer, _) = try await run(backend, model: model, messages: [.user("Say OK.")], tools: [])
        #expect(!answer.isEmpty)
    }

    @Test(arguments: ["deepseek-chat", "deepseek-reasoner"])
    func goesOnFromAnotherProvidersToolTurns(model: String) async throws {
        let (answer, calls) = try await run(backend, model: model, messages: earlier)
        #expect(answer.localizedCaseInsensitiveContains("thursday"))
        print("DeepSeek \(model): \(calls) call(s), answered: \(answer.prefix(80))")
    }
}

@Suite(.enabled(if: !(environment["ANTHROPIC_API_KEY"] ?? "").isEmpty), .serialized)
struct LiveAnthropicHarnessTests {
    let backend = AnthropicBackend(apiKey: environment["ANTHROPIC_API_KEY"] ?? "")

    @Test func takesTheLargerOutputLimitAndAToolLoop() async throws {
        let (answer, calls) = try await run(backend, model: "claude-haiku-5-5", messages: [.user("What does my note 'plans' say?")])
        #expect(calls >= 1)
        #expect(answer.localizedCaseInsensitiveContains("thursday"))
    }

    @Test func anAgentWithoutToolsGoesOnAfterOneWithThem() async throws {
        let (answer, _) = try await run(backend, model: "claude-haiku-5-5", messages: earlier, tools: [])
        #expect(answer.localizedCaseInsensitiveContains("thursday"))
    }

    @Test func aTurnCutOffWhileThinkingLeavesAConversationThatGoesOn() async throws {
        // So little room that the thinking is cut; the runtime asks again with more, and the next turn goes on.
        let hard: [ModelMessage] = [.user("Think carefully step by step: how many primes are there below 500? Then give the number.")]
        let (first, _) = try await run(backend, model: "claude-opus-5-5", messages: hard, tools: [], maxTokens: 1_024, effort: "high")
        #expect(!first.isEmpty)
        print("Opus after a cut: \(first.suffix(120))")
    }
}

@Suite(.enabled(if: !(environment["OPENROUTER_API_KEY"] ?? "").isEmpty), .serialized)
struct LiveOpenRouterHarnessTests {
    let backend = OpenAICompatibleBackend(server: .openRouter, apiKey: environment["OPENROUTER_API_KEY"])

    @Test(arguments: ["anthropic/claude-haiku-5-5", "deepseek/deepseek-chat"])
    func keepsGoingThroughAToolLoopWithReasoning(model: String) async throws {
        let (answer, calls) = try await run(backend, model: model, messages: [.user("What does my note 'plans' say?")], effort: "low")
        #expect(calls >= 1)
        #expect(answer.localizedCaseInsensitiveContains("thursday"))
    }
}
