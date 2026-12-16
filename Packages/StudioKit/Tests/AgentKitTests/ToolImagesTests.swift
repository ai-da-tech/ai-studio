import Foundation
import Synchronization
import Testing
@testable import AgentKit

/// Pictures in tool results — a screenshot — go to a model that sees, the latest few only, and are never kept.
@Suite struct ToolImagesTests {
    let picture = ImagePart(mediaType: "image/png", data: Data([1, 2, 3]))

    @Test func aResultKeptBeforeThemStillReads() throws {
        let old = Data(#"{"content":"ok","isError":false}"#.utf8)
        #expect(try JSONDecoder().decode(ToolResult.self, from: old) == ToolResult("ok"))
        // Without pictures it is written as before; with them they go along.
        #expect(String(decoding: try JSONEncoder().encode(ToolResult("ok")), as: UTF8.self).contains("images") == false)
        let shot = ToolResult("screen", images: [picture])
        #expect(try JSONDecoder().decode(ToolResult.self, from: JSONEncoder().encode(shot)) == shot)
    }

    @Test func onlyTheLatestPicturesStay() {
        func step(_ id: String) -> ModelMessage {
            ModelMessage(role: .tool, parts: [.toolResult(callID: id, result: ToolResult("shot \(id)", images: [picture]))])
        }
        let messages = [step("a"), step("b"), step("c"), step("d")]
        let kept = ContextBudget.keepingLatestImages(messages, keep: 2)
        func images(_ message: ModelMessage) -> Int {
            message.parts.reduce(0) { if case .toolResult(_, let result) = $1 { $0 + result.images.count } else { $0 } }
        }
        #expect(kept.map(images) == [0, 0, 1, 1])
        guard case .toolResult(_, let first) = kept[0].parts[0] else { Issue.record("no result"); return }
        #expect(first.content == "shot a\n[A picture went with this; it isn't kept.]")
        #expect(ContextBudget.withoutImages(messages).map(images) == [0, 0, 0, 0])
        #expect(ContextBudget.tokens(messages[0]) > 1_600)
    }

    struct ShotTool: Tool {
        var spec = ToolSpec(name: "screenshot", description: "A screenshot.", risk: .read)
        func call(_ arguments: JSONValue) async throws -> ToolResult {
            ToolResult("Window (100×100).", images: [ImagePart(mediaType: "image/png", data: Data([9]))])
        }
    }

    /// The scripted backend as one whose model sees.
    struct Seeing: ModelBackend {
        let inner: ScriptedBackend
        var seesImages: Bool { true }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> { inner.stream(request) }
    }

    private func run(seeing: Bool) async throws -> (sent: [ModelRequest], kept: [ModelMessage]) {
        let call = ToolCall(id: "1", name: "screenshot")
        let backend = ScriptedBackend([
            [.finished(ModelTurn(parts: [.toolCall(call)], stopReason: .toolUse))],
            [.text("Seen."), .finished(ModelTurn(parts: [.text("Seen.")], stopReason: .endTurn))],
        ])
        let runtime = AgentRuntime(backend: seeing ? Seeing(inner: backend) : backend, tools: [ShotTool()])
        var kept: [ModelMessage] = []
        let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "", model: "m")
        for try await event in runtime.run(profile, messages: [.user("Look")]) {
            if case .finished(let messages) = event { kept = messages }
        }
        return (backend.recorded, kept)
    }

    private func pictures(in request: ModelRequest) -> Int {
        request.messages.flatMap(\.parts).reduce(0) { if case .toolResult(_, let result) = $1 { $0 + result.images.count } else { $0 } }
    }

    @Test func aModelThatSeesGetsThePicture() async throws {
        let (sent, kept) = try await run(seeing: true)
        #expect(pictures(in: sent[1]) == 1)
        // The conversation kept names it, without its bytes.
        let results = kept.flatMap(\.parts).compactMap { if case .toolResult(_, let result) = $0 { result } else { nil } }
        #expect(results.map(\.images.count) == [0])
        #expect(results.first?.content.contains("A picture went with this") == true)
    }

    @Test func aModelThatDoesntSeeGetsTheText() async throws {
        let (sent, _) = try await run(seeing: false)
        #expect(pictures(in: sent[1]) == 0)
        let text = sent[1].messages.flatMap(\.parts).compactMap { if case .toolResult(_, let result) = $0 { result.content } else { nil } }
        #expect(text == ["Window (100×100).\n[A picture went with this; it isn't kept.]"])
    }

    @Test func aRequestWithoutToolsGetsThePictureAsAPicture() {
        let message = ModelMessage(role: .tool, parts: [.toolResult(callID: "1", result: ToolResult("shot", images: [picture]))]).withToolsAsText
        #expect(message.role == .user)
        #expect(message.parts == [.text("[Result: shot]"), .image(picture)])
    }

    @Test func readOnlyRolesGetWindowActionsAskingEachTime() {
        struct Press: Tool {
            var spec = ToolSpec(name: "app_press", description: "Presses.", risk: .write)
            func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("pressed") }
        }
        struct Write: Tool {
            var spec = ToolSpec(name: "write_file", description: "Writes.", risk: .write)
            func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("") }
        }
        let tools = ReadingShell.readOnly([Press(), Write()])
        #expect(tools.map(\.spec.name) == ["app_press"])
        #expect(tools[0].spec.risk == .read && tools[0].spec.alwaysAsks)
        #expect(AgentMode.plan.verdict(for: ToolCall(id: "1", name: "app_press"), spec: tools[0].spec) == .ask)
    }
}
