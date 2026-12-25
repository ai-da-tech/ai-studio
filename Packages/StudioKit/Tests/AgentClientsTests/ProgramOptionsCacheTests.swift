import AgentKit
import Foundation
import Testing
@testable import AgentClients

@Suite struct ProgramOptionsCacheTests {
    private func cache() -> ProgramOptionsCache {
        let name = "ProgramOptionsCacheTests." + UUID().uuidString
        return ProgramOptionsCache(defaults: UserDefaults(suiteName: name)!, key: "k")
    }

    private func options() -> [AgentConfigOption] {
        [
            AgentConfigOption(id: "model", name: "Model", category: "model", currentValue: "auto",
                              choices: [.init(value: "auto", name: "Auto"), .init(value: "gpt-5", name: "GPT-5")]),
            AgentConfigOption(id: "think", name: "Think", category: "thought_level", currentValue: "low",
                              choices: [.init(value: "low", name: "Low"), .init(value: "high", name: "High")]),
            AgentConfigOption(id: "_modes", name: "Mode", category: "mode", currentValue: "agent",
                              choices: [.init(value: "agent", name: "Agent"), .init(value: "plan", name: "Plan")]),
            AgentConfigOption(id: "other", name: "Other", category: "x", currentValue: "a", choices: []),
        ]
    }

    @Test func keepsWhatTheLastSessionReportedPerHost() {
        let cache = cache()
        cache.record(options(), program: .cursor, host: "local", at: Date(timeIntervalSince1970: 1))
        cache.record([AgentConfigOption(id: "model", name: "Model", category: "model", currentValue: "x", choices: [.init(value: "x", name: "X")])],
                     program: .cursor, host: "ssh:a", at: Date(timeIntervalSince1970: 2))
        let local = cache.snapshot(program: .cursor, host: "local")
        #expect(local?.models.map(\.value) == ["auto", "gpt-5"])
        #expect(local?.efforts.map(\.value) == ["low", "high"])
        #expect(local?.modes.map(\.value) == ["agent", "plan"])
        #expect(local?.options.count == 3)
        #expect(cache.latest(program: .cursor)?.models.map(\.value) == ["x"])
        #expect(cache.snapshot(program: .kiro, host: "local") == nil)
        #expect(cache.latest(program: .kiro) == nil)
    }

    @Test func additionalChoicesSurviveAndCodexFlagsAreQuoted() {
        let cache = cache()
        let speed = AgentConfigOption(id: "speed", name: "Speed", category: "speed", currentValue: "fast",
                                      choices: [.init(value: "fast", name: "Fast")])
        cache.record([speed], program: .cursor, host: "local")
        #expect(cache.latest(program: .cursor)?.options == [speed])
        for thread: String? in [nil, "existing"] {
            let line = CodexSession.command(prompt: "Hello", thread: thread, skipApprovals: false, model: "custom model", effort: "high")
            #expect(line.contains("--model 'custom model' -c 'model_reasoning_effort=high'"))
        }
    }

    @Test func anEmptyReportKeepsTheEarlierOne() {
        let cache = cache()
        cache.record(options(), program: .kiro, host: "local")
        cache.record([], program: .kiro, host: "local")
        #expect(cache.snapshot(program: .kiro, host: "local")?.models.count == 2)
    }

    @Test func modelsStateBecomesAnOption() {
        let state = JSONValue.object([
            "currentModelId": .string("a"),
            "availableModels": .array([.object(["modelId": .string("a"), "name": .string("Alpha")]), .object(["modelId": .string("b")])]),
        ])
        let result = JSONValue.object(["models": state])
        let reported = AgentConfigOption.reported(result)
        #expect(reported.count == 1)
        #expect(reported[0].id == AgentConfigOption.modelsID)
        #expect(reported[0].choices.map(\.name) == ["Alpha", "b"])
    }

    @Test func choiceMatchesValueOrName() {
        let model = options()[0]
        #expect(model.choice(matching: "GPT-5")?.value == "gpt-5")
        #expect(model.choice(matching: "auto")?.value == "auto")
        #expect(model.choice(matching: "nope") == nil)
    }

    @Test func modeFollowsTheRole() {
        let mode = options()[2]
        #expect(mode.modeChoice(for: .manual, readOnly: true) == "plan")
        #expect(mode.modeChoice(for: .plan, readOnly: false) == "plan")
        #expect(mode.modeChoice(for: .manual, readOnly: false) == nil)
        let claude = AgentConfigOption(id: "mode", name: "Mode", category: "mode", currentValue: "default",
                                       choices: [.init(value: "default", name: "Default"), .init(value: "acceptEdits", name: "Accept")])
        #expect(claude.modeChoice(for: .acceptEdits, readOnly: false) == "acceptEdits")
        #expect(claude.modeChoice(for: .manual, readOnly: true) == "default")
    }

    @Test func effortNameUsesTheProgramsNameOrReadsTheValue() {
        let level = AgentConfigOption(id: "t", name: "Thought", category: "thought_level", currentValue: "high",
                                      choices: [.init(value: "high", name: "High"), .init(value: "xhigh", name: "xhigh"), .init(value: "extra_high", name: "Deep thinking")])
        let snapshot = ProgramOptionsCache.Snapshot(options: [level], recorded: Date())
        #expect(snapshot.effortName("extra_high") == "Deep thinking")
        #expect(snapshot.effortName("high") == "High")
        #expect(snapshot.effortName("xhigh") == "Xhigh")
        #expect(snapshot.effortName("some-level") == "Some level")
    }
}

extension ProgramOptionsCacheTests {
    @Test func localConfigurationChangeKeepsOtherHostsAndAgents() {
        let cache = cache()
        cache.record(options(), program: .opencode, host: "ssh:a")
        cache.record(options(), program: .cursor, host: "local")
        cache.record(options(), program: .opencode, host: "local")
        cache.invalidate(program: .opencode, host: "local")
        #expect(cache.snapshot(program: .opencode, host: "local") == nil)
        #expect(cache.snapshot(program: .opencode, host: "ssh:a") != nil)
        #expect(cache.snapshot(program: .cursor, host: "local") != nil)
    }
}
