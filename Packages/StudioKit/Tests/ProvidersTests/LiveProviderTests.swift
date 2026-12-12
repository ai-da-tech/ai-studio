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
