import Testing
@testable import AgentKit

@Suite struct ContextBudgetTests {
    let thinking = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("thinking"), "signature": .string("s")]))

    private func conversation() -> [ModelMessage] {
        let call = ToolCall(id: "1", name: "read_file", arguments: .object([:]))
        return [
            .user(String(repeating: "a", count: 3_000)),
            ModelMessage(role: .assistant, parts: [thinking, .toolCall(call)]),
            ModelMessage(role: .tool, parts: [.toolResult(callID: "1", result: ToolResult(String(repeating: "b", count: 3_000)))]),
            ModelMessage(role: .assistant, parts: [thinking, .text("done")]),
            .user("second"),
            ModelMessage(role: .assistant, parts: [thinking, .text("ok")]),
            .user("third"),
        ]
    }

    @Test func allOfItWithoutALimitOrWhenItFits() {
        #expect(ContextBudget.fit(conversation(), system: "", tools: [], limit: nil) == conversation())
        #expect(ContextBudget.fit(conversation(), system: "", tools: [], limit: 100_000) == conversation())
    }

    @Test func theOldestTurnsGoWholeAndEarlierThinkingWithThem() {
        let fitted = ContextBudget.fit(conversation(), system: "", tools: [], limit: 500)
        // From "second": the tool call keeps its result by going with it, and the answer before "third" loses its thinking.
        #expect(fitted == [.user("second"), ModelMessage(role: .assistant, parts: [.text("ok")]), .user("third")])
    }

    @Test func theLastMessageStaysEvenWhenItAloneIsTooMuch() {
        let fitted = ContextBudget.fit(conversation(), system: String(repeating: "s", count: 9_000), tools: [], limit: 500)
        #expect(fitted == [.user("third")])
    }
}
