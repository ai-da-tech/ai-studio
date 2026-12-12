import AgentKit
import Foundation
import Testing
@testable import Providers

/// Calls real servers; runs only when their key is in the environment, such as
/// `DEEPSEEK_API_KEY=… swift test --filter LiveProviderTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"] != nil))
struct LiveProviderTests {
    private let backend = OpenAICompatibleBackend(server: .deepSeek, apiKey: ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"])

    private func turn(_ request: ModelRequest) async throws -> (text: String, turn: ModelTurn?) {
        var text = ""
        var finished: ModelTurn?
        for try await event in backend.stream(request) {
            switch event {
            case .text(let fragment): text += fragment
            case .thinking, .toolCall: break
            case .finished(let turn): finished = turn
            }
        }
        return (text, finished)
    }

    @Test func deepSeekAnswersAndCountsTokens() async throws {
        let (text, turn) = try await turn(ModelRequest(model: "deepseek-chat", system: "Answer in one word.", messages: [.user("Say hello.")], tools: [], maxTokens: 20))
        #expect(!text.isEmpty)
        #expect(turn?.stopReason == .endTurn)
        #expect((turn?.usage?.input ?? 0) > 0)
        #expect((turn?.usage?.output ?? 0) > 0)
    }

    @Test func deepSeekCallsATool() async throws {
        let weather = ToolSpec(
            name: "get_weather", description: "The weather in a city.",
            inputSchema: .object(["type": .string("object"), "properties": .object(["city": .object(["type": .string("string")])]), "required": .array([.string("city")])]),
            risk: .read
        )
        let (_, turn) = try await turn(ModelRequest(model: "deepseek-chat", system: "Use the tools.", messages: [.user("What is the weather in Moscow?")], tools: [weather], maxTokens: 200))
        #expect(turn?.stopReason == .toolUse)
        let call = turn?.parts.compactMap { part -> ToolCall? in if case .toolCall(let call) = part { call } else { nil } }.first
        #expect(call?.name == "get_weather")
        #expect(call?.arguments["city"]?.stringValue?.isEmpty == false)
        #expect(turn?.usage != nil)
    }
}

/// xAI's Grok: `XAI_API_KEY=… swift test --filter LiveGrokTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["XAI_API_KEY"] != nil))
struct LiveGrokTests {
    private let backend = OpenAICompatibleBackend(server: .xAI, apiKey: ProcessInfo.processInfo.environment["XAI_API_KEY"])
    private let model = ProcessInfo.processInfo.environment["XAI_MODEL"] ?? "grok-4.7"

    @Test func grokAnswersAndCallsATool() async throws {
        let weather = ToolSpec(
            name: "get_weather", description: "The weather in a city.",
            inputSchema: .object(["type": .string("object"), "properties": .object(["city": .object(["type": .string("string")])]), "required": .array([.string("city")])]),
            risk: .read
        )
        var finished: ModelTurn?
        for try await event in backend.stream(ModelRequest(model: model, system: "Use the tools.", messages: [.user("What is the weather in Moscow?")], tools: [weather], maxTokens: 400)) {
            if case .finished(let turn) = event { finished = turn }
        }
        #expect(finished?.stopReason == .toolUse)
        #expect(finished?.toolCalls.first?.name == "get_weather")
        #expect((finished?.usage?.output ?? 0) > 0)
    }
}

/// OpenAI through the Responses API, two steps of one turn — a tool call, then the answer with the reasoning sent
/// back: `OPENAI_API_KEY=… swift test --filter LiveOpenAIResponsesTests` (`OPENAI_MODEL`, gpt-5-mini by default).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENAI_API_KEY"] != nil))
struct LiveOpenAIResponsesTests {
    private let backend = OpenAIResponsesBackend(apiKey: ProcessInfo.processInfo.environment["OPENAI_API_KEY"])
    private let model = ProcessInfo.processInfo.environment["OPENAI_MODEL"] ?? "gpt-5-mini"

    private func turn(_ request: ModelRequest) async throws -> (text: String, thinking: String, turn: ModelTurn?) {
        var text = "", thinking = ""
        var finished: ModelTurn?
        for try await event in backend.stream(request) {
            switch event {
            case .text(let fragment): text += fragment
            case .thinking(let fragment): thinking += fragment
            case .toolCall: break
            case .finished(let turn): finished = turn
            }
        }
        return (text, thinking, finished)
    }

    @Test(.timeLimit(.minutes(2))) func aToolCallThenTheAnswerWithItsReasoningSentBack() async throws {
        let weather = ToolSpec(
            name: "get_weather", description: "The weather in a city.",
            inputSchema: .object(["type": .string("object"), "properties": .object(["city": .object(["type": .string("string")])]), "required": .array([.string("city")])]),
            risk: .read
        )
        let system = "Use the tools. Answer in one short sentence."
        let question = ModelMessage.user("What is the weather in Moscow?")
        let first = try await turn(ModelRequest(model: model, system: system, messages: [question], tools: [weather], maxTokens: 2_000, effort: "low"))
        let step = try #require(first.turn)
        let reasoning = step.parts.filter { if case .opaque(let provider, _) = $0 { provider == OpenAIResponsesBackend.provider } else { false } }
        print("step 1:", step.stopReason, "reasoning items:", reasoning.count, "summary:", first.thinking.prefix(200), "usage:", step.usage as Any)
        #expect(step.stopReason == .toolUse)
        let call = try #require(step.toolCalls.first)
        #expect(call.name == "get_weather")

        let second = try await turn(ModelRequest(
            model: model, system: system,
            messages: [question, ModelMessage(role: .assistant, parts: step.parts),
                       ModelMessage(role: .tool, parts: [.toolResult(callID: call.id, result: ToolResult("Snow, -7 °C."))])],
            tools: [weather], maxTokens: 2_000, effort: "low"))
        print("step 2:", second.turn?.stopReason as Any, "text:", second.text, "usage:", second.turn?.usage as Any)
        #expect(second.turn?.stopReason == .endTurn)
        #expect(second.text.contains("7") || second.text.lowercased().contains("snow"))
    }
}
