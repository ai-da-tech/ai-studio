import AgentKit
@testable import AgentClients
import Testing

@Suite struct ACPUsageEstimateTests {
    @Test func eachCallReadsTheConversationOnceAndWritesWhatTheAgentSaid() {
        var estimate = ACPUsageEstimate()
        estimate.asked(4_000)
        // The first words start a call: it reads the instructions and the question.
        #expect(estimate.said(400) == TokenUsage(input: ACPUsageEstimate.base + 1_000, output: 0))
        // More words in the same call read nothing again.
        #expect(estimate.said(400) == nil)
        // A tool's return: what was said is written; the next words are a new call, reading the result too.
        #expect(estimate.returned(8_000) == TokenUsage(input: 0, output: 200))
        #expect(estimate.said(40) == TokenUsage(input: ACPUsageEstimate.base + (4_000 + 800 + 8_000) / 4, output: 0))
        #expect(estimate.flush() == TokenUsage(input: 0, output: 10))
        #expect(estimate.flush() == nil)
    }

    @Test func exactUsageDoesNotGetAnEstimatedTail() {
        var estimate = ACPUsageEstimate()
        estimate.asked(100)
        _ = estimate.said(583)
        let context = estimate.context
        estimate.reportedUsage()
        #expect(estimate.flush() == nil)
        #expect(estimate.context == context)
        estimate.asked(4)
        _ = estimate.said(5)
        #expect(estimate.flush() == TokenUsage(input: 0, output: 1))
    }

    @Test func theAgentsOwnGaugeReplacesTheGuess() {
        var estimate = ACPUsageEstimate()
        estimate.asked(400)
        _ = estimate.said(400)
        estimate.told(used: 50_000)
        _ = estimate.returned(4_000)
        #expect(estimate.said(4) == TokenUsage(input: 50_000 + 1_000, output: 0))
        estimate.told(used: 0)
        #expect(estimate.context == 50_000 + 1_001)
    }

    @Test func aFinishedToolsSizeIsItsOutput() {
        let raw: JSONValue = .object(["rawOutput": .string("12345")])
        #expect(ExternalAgentSession.resultSize(raw) == 5)
        let content: JSONValue = .object(["content": .array([
            .object(["type": .string("content"), "content": .object(["text": .string("abc")])]),
            .object(["type": .string("diff"), "newText": .string("defg")]),
        ])])
        #expect(ExternalAgentSession.resultSize(content) == 7)
    }
}
