import Foundation
import Testing
@testable import AgentKit

@Suite struct ContextBudgetTests {
    @Test func longHistoryOnlyMeasuresTheNextPage() {
        let turns = Array(repeating: 16_000, count: 10_000)
        var measured = 0
        let size = ChatHistoryPage.count(turns.dropLast(12)) { measured += 1; return $0 }
        #expect(size == 1)
        #expect(measured == 2)
        #expect(turns.suffix(12).reduce(0, +) == 192_000)
        #expect(turns.suffix(size).reduce(0, +) == 16_000)
    }

    @Test func instructionCacheTracksScopeAndExactBytes() {
        var cache = InstructionCache()
        #expect(cache.assemble(["role", nil, "rules"]) == "role\n\nrules")
        #expect(cache.assemble(["role", "rules"]) == "role\n\nrules")
        #expect(cache.assemble(["other", "/é", "rules"]) == "other\n\n/é\n\nrules")
        let changed = cache.assemble(["other", "/e\u{301}", "rules"])
        #expect(changed.utf8.elementsEqual("other\n\n/e\u{301}\n\nrules".utf8))
        #expect(cache.assemble([]).isEmpty)
    }

    @Test func chatPageBoundsLayoutAndKeepsTheNewestAnswer() {
        #expect(ChatHistoryPage.count([Int]()) { $0 } == 0)
        #expect(ChatHistoryPage.count(Array(repeating: 1, count: 100)) { $0 } == 12)
        #expect(ChatHistoryPage.count([1, 12_000, 12_000]) { $0 } == 2)
        #expect(ChatHistoryPage.count([1, 100_000]) { $0 } == 1)
    }

    @Test func compactionKeepsTheBriefAndLatestConstraintWithinTheByteLimit() {
        let messages: [ModelMessage] = [.user("Задача 🧭"), .user(String(repeating: "🙂", count: 500)), .user("Только Swift")]
        for limit in 96...112 {
            let text = ContextBudget.plainText(messages, limit: limit)
            #expect(text.utf8.count <= limit)
            #expect(text.hasPrefix("User: Задача 🧭"))
            #expect(text.hasSuffix("Только Swift"))
            #expect(!text.contains("�"))
        }
    }

    @Test func reportDefaultsKeepFindingsAndConclusion() {
        let report = ContextBudget.report("start" + String(repeating: "x", count: 15_000) + "end")
        #expect(report.hasPrefix("start"))
        #expect(report.hasSuffix("end"))
        #expect(report.count < 3_100)
    }

    @Test func batchedResultsShareOneMessageEnvelope() {
        let calls = ["read_file", "list_files"].map { ToolCall(id: $0, name: $0, arguments: .object([:])) }
        let messages = [
            ModelMessage(role: .assistant, parts: calls.map { .toolCall($0) }),
            ModelMessage(role: .tool, parts: calls.map { .toolResult(callID: $0.id, result: ToolResult("data")) }),
        ]
        let request = ModelRequest(model: "m", system: "", messages: messages, tools: [], maxTokens: 200)
        let estimate = RequestEstimate(request, retry: false, summary: false)
        #expect(estimate.byTool.count == 2)
        #expect(estimate.byTool.values.reduce(0, +) == estimate.results)
    }

    @Test func inputCategoriesAddUpWithoutDoubleCounting() {
        let tools = [ToolSpec(name: "check", description: "Test", risk: .read)]
        let request = ModelRequest(model: "m", system: "rules", messages: conversation(), tools: tools, maxTokens: 200)
        let estimate = RequestEstimate(request, retry: true, summary: true)
        var all = RequestEstimate()
        all.add(estimate, subagent: true)
        #expect(all.total == ContextBudget.size(conversation(), system: "rules", tools: tools))
        #expect(all.delegated == all.total && all.summaries == all.total && all.retries == all.total)
        #expect(all.results > 1_000 && all.tools > 0 && all.history > 1_000)
        #expect(all.byTool.values.reduce(0, +) == all.results)
        #expect(all.topTools(1).first?.tokens == all.byTool.values.max())
        let old = try! JSONDecoder().decode(RequestEstimate.self, from: Data(#"{"system":3,"tools":1,"history":2,"results":4,"retries":0,"summaries":0,"delegated":0}"#.utf8))
        #expect(old.total == 10 && old.byTool.isEmpty)
    }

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
