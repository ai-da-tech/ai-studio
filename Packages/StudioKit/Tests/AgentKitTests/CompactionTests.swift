import Testing
@testable import AgentKit

@Suite struct CompactionTests {
    @Test func largeWindowFoldsHistoryButKeepsTheLatestQuestion() async throws {
        let backend = ScriptedBackend([answer("Summary"), answer("Done")])
        var profile = AgentProfile(id: "lead", displayName: "Lead", systemPrompt: "", model: "m")
        profile.window = 500_000
        let history: [ModelMessage] = [.user(String(repeating: "abc", count: 100_000)), .user("latest")]
        for try await _ in AgentRuntime(backend: backend, tools: []).run(profile, messages: history) {}
        #expect(backend.recorded.count == 2)
        #expect(backend.recorded.last?.messages.last == .user("latest"))
        #expect(backend.recorded.last?.messages.first?.text.hasPrefix(ContextBudget.summaryHeading) == true)
    }

    private func answer(_ text: String) -> [ModelEvent] {
        [.finished(ModelTurn(parts: [.text(text)], stopReason: .endTurn, usage: TokenUsage(input: 10, output: 5)))]
    }

    private let long = [
        ModelMessage.user(String(repeating: "first question ", count: 200)),
        ModelMessage(role: .assistant, parts: [.opaque(provider: "anthropic", block: .object([:])), .text(String(repeating: "first answer ", count: 200))]),
        .user("second question"),
        ModelMessage(role: .assistant, parts: [.opaque(provider: "anthropic", block: .object([:])), .text("second answer")]),
        .user("third question"),
    ]

    @Test func pastThreeQuartersTheEarlierTurnsBecomeASummary() async throws {
        let backend = ScriptedBackend([answer("- The user asked twice."), answer("Third answer.")])
        var profile = AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "", model: "m")
        profile.window = 800
        var events: [AgentEvent] = []
        for try await event in AgentRuntime(backend: backend, tools: []).run(profile, messages: long) { events.append(event) }
        #expect(events.contains(.compacted("- The user asked twice.")))
        guard case .finished(let all)? = events.last else { Issue.record("no end"); return }
        #expect(all.first?.text == ContextBudget.summaryHeading + "\n\n- The user asked twice.")
        // The latest turns stay whole, without the thinking written on the history that was summed up.
        #expect(Array(all.dropFirst().prefix(3)) == [.user("second question"), ModelMessage(role: .assistant, parts: [.text("second answer")]), .user("third question")])
        let requests = backend.recorded
        #expect(requests.count == 2)
        #expect(requests[0].tools.isEmpty && requests[0].messages.first?.text.contains("first answer") == true)
        #expect(requests[1].messages.first?.text.hasPrefix(ContextBudget.summaryHeading) == true)
        #expect(events.filter { if case .usage = $0 { true } else { false } }.count == 2)
    }

    @Test func theSummaryIsWrittenByTheCheaperModelWhenItFits() async throws {
        let backend = ScriptedBackend([answer("- Summary."), answer("Third answer.")])
        var profile = AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "", model: "opus")
        profile.window = 800
        profile.effort = "high"
        profile.summaryModel = "haiku"
        profile.summaryEffort = "low"
        profile.summaryWindow = 200_000
        var events: [AgentEvent] = []
        for try await event in AgentRuntime(backend: backend, tools: []).run(profile, messages: long) { events.append(event) }
        let requests = backend.recorded
        #expect(requests.map(\.model) == ["haiku", "opus"])
        #expect(requests[0].effort == "low")
        // Its tokens at its price.
        #expect(events.contains(.usageOf(model: "haiku", TokenUsage(input: 10, output: 5))))

        // A part to fold too big for its window goes to the agent's own model.
        profile.summaryWindow = 100
        let again = ScriptedBackend([answer("- Summary."), answer("Third answer.")])
        for try await _ in AgentRuntime(backend: again, tools: []).run(profile, messages: long) {}
        #expect(again.recorded.map(\.model) == ["opus", "opus"])
    }

    @Test func withinItOrWithoutABudgetNothingIsSummedUp() async throws {
        let backend = ScriptedBackend([answer("Done.")])
        var profile = AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "", model: "m")
        for try await _ in AgentRuntime(backend: backend, tools: []).run(profile, messages: long) {}
        profile.window = 100_000
        for try await _ in AgentRuntime(backend: backend, tools: []).run(profile, messages: long) {}
        #expect(backend.recorded.count == 2)
        #expect(backend.recorded.allSatisfy { $0.messages.count == long.count })
    }
}
