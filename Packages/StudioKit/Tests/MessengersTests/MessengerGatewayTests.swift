import AgentKit
import Foundation
import Synchronization
import Testing
@testable import Messengers

/// An engine in memory: events pushed by the test, what the bot wrote kept.
final class FakeEngine: MessengerEngine {
    let kind = MessengerKind.telegram
    let textLimit = 50
    private let state = Mutex<(queue: [MessengerEvent], sent: [(chat: String, text: String, buttons: [MessengerButton])], edits: Int, acks: [String])>(([], [], 0, []))

    func push(_ event: MessengerEvent) { state.withLock { $0.queue.append(event) } }
    func texts(to chat: String) -> [String] { state.withLock { $0.sent.filter { $0.chat == chat }.map(\.text) } }
    var lastButtons: [MessengerButton] { state.withLock { $0.sent.last?.buttons ?? [] } }
    var edits: Int { state.withLock { $0.edits } }
    var acks: [String] { state.withLock { $0.acks } }

    func connect() async throws -> String { "fake_bot" }

    func events() -> AsyncThrowingStream<MessengerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    let events = state.withLock { state in
                        defer { state.queue = [] }
                        return state.queue
                    }
                    events.forEach { continuation.yield($0) }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func send(_ text: String, to chat: String, buttons: [MessengerButton]) async throws -> String {
        state.withLock {
            $0.sent.append((chat, text, buttons))
            return String($0.sent.count)
        }
    }

    func edit(_ message: String, in chat: String, text: String) async throws { state.withLock { $0.edits += 1 } }
    func acknowledge(_ press: String) async throws { state.withLock { $0.acks.append(press) } }
}

private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

private func reply(_ text: String, to messages: [ModelMessage]) -> AsyncThrowingStream<AgentEvent, any Error> {
    AsyncThrowingStream { continuation in
        continuation.yield(.finished(messages + [ModelMessage(role: .assistant, parts: [.text(text)])]))
        continuation.finish()
    }
}

@Suite struct MessengerGatewayTests {
    @Test func projectCommandsRequireDirectChatAndApproval() async throws {
        let engine = FakeEngine()
        let commands = Mutex<[String]>([])
        let gateway = MessengerGateway(engine: engine, allowed: ["7"], asks: true, projectCommand: { title in
            commands.withLock { $0.append(title ?? "list") }
            return "OK"
        }) { _, _ in reply("unexpected", to: []) }
        await gateway.handle(.message(chat: "7", from: "A", text: "/tasks", direct: false))
        await gateway.handle(.message(chat: "7", from: "A", text: "/task Fix", direct: true))
        try await until { !engine.lastButtons.isEmpty }
        #expect(commands.withLock { $0.isEmpty })
        await gateway.handle(.button(id: "p", chat: "7", message: "1", data: engine.lastButtons[0].data))
        try await until { commands.withLock { $0 == ["Fix"] } }
    }

    @Test func allowedChatsTalkToTheAgentAndOnlyDirectStrangersHearBack() async throws {
        let engine = FakeEngine()
        let strangers = Mutex<[String]>([])
        let gateway = MessengerGateway(engine: engine, allowed: ["7"], asks: false, onStranger: { id, _ in strangers.withLock { $0.append(id) } }) { messages, _ in
            reply("You said: \(messages.last!.text) (\(messages.count))", to: messages)
        }
        let running = Task { await gateway.run() }
        defer { running.cancel() }
        engine.push(.message(chat: "9", from: "Ann", text: "hello", direct: true))
        engine.push(.message(chat: "server-channel", from: "Bob", text: "hello", direct: false))
        engine.push(.message(chat: "7", from: "Ann", text: "hello", direct: true))
        try await until { engine.texts(to: "7").count == 1 && engine.texts(to: "9").count == 1 }
        engine.push(.message(chat: "7", from: "Ann", text: "again", direct: true))
        try await until { engine.texts(to: "7").count == 2 }
        #expect(engine.texts(to: "7") == ["You said: hello (1)", "You said: again (3)"])
        #expect(engine.texts(to: "9").first?.contains("9") == true)
        #expect(engine.texts(to: "server-channel").isEmpty)
        #expect(strangers.withLock { $0 } == ["9", "server-channel"])
    }

    @Test func changesWaitForAllowAndLongAnswersComeInPieces() async throws {
        let engine = FakeEngine()
        let tool = ToolSpec(name: "write_file", description: "", inputSchema: .object([:]), risk: .write)
        let gateway = MessengerGateway(engine: engine, allowed: ["7"], asks: true) { messages, gate in
            let first = await gate.decide(ToolCall(id: "1", name: "write_file"), spec: tool)
            let second = await gate.decide(ToolCall(id: "2", name: "write_file"), spec: tool)
            return reply("\(first) then \(second)\n" + String(repeating: "x", count: 40), to: messages)
        }
        let running = Task { await gateway.run() }
        defer { running.cancel() }
        engine.push(.message(chat: "7", from: "Ann", text: "write", direct: true))
        try await until { engine.lastButtons.count == 2 }
        let allow = engine.lastButtons[0].data
        engine.push(.button(id: "p0", chat: "8", message: "1", data: allow))   // another chat's press doesn't count
        engine.push(.button(id: "p1", chat: "7", message: "1", data: allow))
        try await until { engine.texts(to: "7").count == 2 }
        engine.push(.button(id: "p2", chat: "7", message: "2", data: engine.lastButtons[1].data))
        try await until { engine.texts(to: "7").count == 4 }
        #expect(Array(engine.texts(to: "7").suffix(2)) == ["allow then deny", String(repeating: "x", count: 40)])
        // Edits and acknowledgements finish independently of the reply and one another.
        try await until { engine.edits == 2 && engine.acks.count == 3 }
        #expect(engine.acks.sorted() == ["p0", "p1", "p2"])
    }

    @Test func piecesCutAtLineEnds() {
        let text = String(repeating: "a", count: 30) + "\n" + String(repeating: "b", count: 30)
        #expect(Messenger.pieces(text, limit: 40) == [String(repeating: "a", count: 30), String(repeating: "b", count: 30)])
        #expect(Messenger.pieces("short", limit: 40) == ["short"])
    }
}
