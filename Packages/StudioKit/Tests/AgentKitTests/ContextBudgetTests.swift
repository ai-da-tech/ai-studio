import Testing
@testable import AgentKit

@Suite struct ContextBudgetTests {
    @Test func reportBatchesPreserveOrderAndNeverSplitReports() {
        let large = String(repeating: "я", count: 6_001)
        var queue = ["one", "two", large, "last"]
        #expect(ContextBudget.takeReports(from: &queue) == "one\n\ntwo")
        #expect(ContextBudget.takeReports(from: &queue) == large)
        #expect(ContextBudget.takeReports(from: &queue) == "last")
        #expect(ContextBudget.takeReports(from: &queue) == nil)
    }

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

    /// A run of reads: each result some 8,300 tokens, `thinks` saying whether the model's turns carry thinking.
    private func reads(_ count: Int, thinks: Bool) -> [ModelMessage] {
        var messages: [ModelMessage] = [.user("Read the files.")]
        for index in 0..<count {
            let call = ToolCall(id: "\(index)", name: "read_file", arguments: .object([:]))
            messages.append(ModelMessage(role: .assistant, parts: (thinks ? [thinking] : []) + [.toolCall(call)]))
            messages.append(ModelMessage(role: .tool, parts: [.toolResult(callID: "\(index)", result: ToolResult("line\n" + String(repeating: "x", count: 25_000)))]))
        }
        return messages
    }

    private func clearedCount(_ messages: [ModelMessage]) -> Int {
        messages.flatMap(\.parts).filter { part in
            if case .toolResult(_, let result) = part { result.content.hasPrefix(ContextBudget.clearedMark) } else { false }
        }.count
    }

    @Test func oldResultsAreClearedTogetherOnceTheyAddUp() {
        // Two old results (≈16,700 tokens) aren't enough; three are, and all go at once; the latest four stay.
        #expect(ContextBudget.clearingOldResults(reads(6, thinks: false)) == reads(6, thinks: false))
        let cleared = ContextBudget.clearingOldResults(reads(7, thinks: false))
        #expect(clearedCount(cleared) == 3)
        guard case .toolResult(let id, let result) = cleared[2].parts[0] else { Issue.record("no result"); return }
        #expect(id == "0")
        #expect(result.content.contains("2 lines, which began: line x"))
        #expect(result.content.hasSuffix("Call the tool again if you need it.]"))
        // Cleared again, nothing changes: the cache keeps serving the same bytes.
        #expect(ContextBudget.clearingOldResults(cleared) == cleared)
    }

    @Test func resultsUnderThinkingInThisRunStay() {
        // Claude's thinking is valid only after the history it was written on: within the run nothing goes.
        #expect(ContextBudget.clearingOldResults(reads(7, thinks: true)) == reads(7, thinks: true))
        // Once the user has written again, the earlier run's results go, and its thinking with them.
        let later = ContextBudget.clearingOldResults(reads(7, thinks: true) + [.user("Now fix it.")])
        #expect(clearedCount(later) == 3)
        #expect(!later.dropLast().flatMap(\.parts).contains { if case .opaque = $0 { true } else { false } })
    }
}
