import Foundation
import Synchronization
import Testing
@testable import AgentKit

/// What the user writes while an agent works joins the same run, not a queue for after it.
@Suite struct InterjectionTests {
    private let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "Be brief.", model: "test-model")

    private func finish(_ text: String) -> [ModelEvent] {
        [.text(text), .finished(ModelTurn(parts: [.text(text)], stopReason: .endTurn))]
    }

    @Test func aMessageWrittenDuringAToolCallGoesToTheNextStep() async throws {
        let call = ToolCall(id: "1", name: "echo", arguments: .object(["text": .string("ping")]))
        let backend = ScriptedBackend([[.finished(ModelTurn(parts: [.toolCall(call)], stopReason: .toolUse))], finish("Done, in red")])
        let waiting = Mutex<[String]>(["Make it red"])
        var runtime = AgentRuntime(backend: backend, tools: [EchoTool()])
        runtime.interjections = { waiting.withLock { taken in defer { taken = [] }; return taken } }
        for try await _ in runtime.run(profile, messages: [.user("Paint it")]) {}
        let second = backend.recorded[1].messages
        #expect(second.last?.role == .user)
        #expect(second.last?.text.contains("Make it red") == true)
        #expect(second.last?.text.contains("separate job") == true)
    }

    @Test func anAnswerAboutToEndTheRunGoesOnWithTheMessage() async throws {
        let backend = ScriptedBackend([finish("Blue it is"), finish("Red, then")])
        let waiting = Mutex<[String]>(["No, red"])
        var runtime = AgentRuntime(backend: backend, tools: [])
        runtime.interjections = { waiting.withLock { taken in defer { taken = [] }; return taken } }
        var finished: [ModelMessage] = []
        for try await event in runtime.run(profile, messages: [.user("Paint it")]) {
            if case .finished(let transcript) = event { finished = transcript }
        }
        #expect(backend.recorded.count == 2)
        #expect(finished.last?.text == "Red, then")
        #expect(finished.contains { $0.role == .user && $0.text.contains("No, red") })
    }

    @Test func withNothingWrittenTheRunEndsAsBefore() async throws {
        let backend = ScriptedBackend([finish("Hi")])
        var runtime = AgentRuntime(backend: backend, tools: [])
        runtime.interjections = { [] }
        for try await _ in runtime.run(profile, messages: [.user("Hello")]) {}
        #expect(backend.recorded.count == 1)
    }

    @Test func aToolThatAlwaysAsksCanStillBeGrantedWhenMarkedSo() throws {
        #expect(ToolSpec(name: "shell", description: "", risk: .external, alwaysAsks: true).canBeGranted == false)
        #expect(ToolSpec(name: "app_ui", description: "", risk: .read, alwaysAsks: true, grantable: true).canBeGranted)
        #expect(ToolSpec(name: "read_file", description: "", risk: .read).canBeGranted)
        // Kept before `grantable` was: read as not grantable.
        let old = #"{"name":"screenshot","description":"","inputSchema":{},"risk":"read","alwaysAsks":true}"#
        let spec = try JSONDecoder().decode(ToolSpec.self, from: Data(old.utf8))
        #expect(spec.alwaysAsks && !spec.grantable)
        #expect(spec.with(risk: .write).grantable == false)
        #expect(ToolSpec(name: "x", description: "", risk: .read, alwaysAsks: true, grantable: true).with(risk: .write).grantable)
    }
}
