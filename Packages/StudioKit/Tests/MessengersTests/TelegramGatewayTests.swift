import AgentKit
import Foundation
import Synchronization
import Testing
@testable import Messengers

/// A Telegram that keeps what the bot sent and hands it updates from a queue.
final class FakeTelegram: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [[String: JSONValue]] = []
    private var nextID = 1
    private(set) var sent: [(method: String, body: [String: JSONValue])] = []

    func push(_ update: [String: JSONValue]) {
        lock.withLock {
            var update = update
            update["update_id"] = .number(Double(nextID))
            nextID += 1
            queue.append(update)
        }
    }

    func calls(_ method: String) -> [[String: JSONValue]] { lock.withLock { sent.filter { $0.method == method }.map(\.body) } }

    var bot: TelegramBot {
        TelegramBot(token: "123:abc") { request in
            let method = request.url!.lastPathComponent
            guard case .object(let body) = try JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data("{}".utf8)) else { throw CancellationError() }
            let result: JSONValue = self.lock.withLock {
                self.sent.append((method, body))
                switch method {
                case "getMe": return .object(["username": .string("studio_bot")])
                case "getUpdates":
                    let updates = self.queue
                    self.queue = []
                    return .array(updates.map(JSONValue.object))
                case "sendMessage": return .object(["message_id": .number(Double(self.sent.count))])
                default: return .bool(true)
                }
            }
            if method == "getUpdates", case .array(let items) = result, items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            return JSONValue.object(["ok": .bool(true), "result": result]).json()
        }
    }

    static func message(_ text: String, chat: Int64) -> [String: JSONValue] {
        ["message": .object(["message_id": .number(1), "text": .string(text), "chat": .object(["id": .number(Double(chat))]),
                             "from": .object(["first_name": .string("Ann"), "username": .string("ann")])])]
    }

    static func press(_ data: String, chat: Int64) -> [String: JSONValue] {
        ["callback_query": .object(["id": .string("q1"), "data": .string(data),
                                    "message": .object(["message_id": .number(5), "chat": .object(["id": .number(Double(chat))])])])]
    }
}

private func texts(_ telegram: FakeTelegram, to chat: Int64) -> [String] {
    telegram.calls("sendMessage").compactMap { body in
        guard body["chat_id"] == .number(Double(chat)), case .string(let text)? = body["text"] else { return nil }
        return text
    }
}

private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

@Suite struct TelegramGatewayTests {
    @Test func allowedChatsTalkToTheAgentAndOthersLearnTheirID() async throws {
        let telegram = FakeTelegram()
        let strangers = Mutex<[Int64]>([])
        let gateway = TelegramGateway(bot: telegram.bot, allowed: [7], asks: false, onStranger: { id, _ in strangers.withLock { $0.append(id) } }) { messages, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.finished(messages + [ModelMessage(role: .assistant, parts: [.text("You said: \(messages.last!.text) (\(messages.count) messages)")])]))
                continuation.finish()
            }
        }
        let running = Task { await gateway.run() }
        defer { running.cancel() }
        telegram.push(FakeTelegram.message("hello", chat: 9))
        telegram.push(FakeTelegram.message("hello", chat: 7))
        try await until { texts(telegram, to: 7).count == 1 && texts(telegram, to: 9).count == 1 }
        telegram.push(FakeTelegram.message("again", chat: 7))
        try await until { texts(telegram, to: 7).count == 2 }
        #expect(texts(telegram, to: 7) == ["You said: hello (1 messages)", "You said: again (3 messages)"])
        #expect(texts(telegram, to: 9).first?.contains("9") == true)
        #expect(strangers.withLock { $0 } == [9])
    }

    @Test func changesWaitForAllowInTheChat() async throws {
        let telegram = FakeTelegram()
        let tool = ToolSpec(name: "write_file", description: "", inputSchema: .object([:]), risk: .write)
        let gateway = TelegramGateway(bot: telegram.bot, allowed: [7], asks: true) { messages, gate in
            AsyncThrowingStream { continuation in
                Task {
                    let first = await gate.decide(ToolCall(id: "1", name: "write_file", arguments: .object(["path": .string("a")])), spec: tool)
                    let second = await gate.decide(ToolCall(id: "2", name: "write_file"), spec: tool)
                    continuation.yield(.finished(messages + [ModelMessage(role: .assistant, parts: [.text("\(first) then \(second)")])]))
                    continuation.finish()
                }
            }
        }
        let running = Task { await gateway.run() }
        defer { running.cancel() }
        telegram.push(FakeTelegram.message("write", chat: 7))
        try await until { texts(telegram, to: 7).count == 1 }
        let question = try #require(telegram.calls("sendMessage").first)
        guard case .object(let markup)? = question["reply_markup"], case .array(let rows)? = markup["inline_keyboard"],
              case .array(let row)? = rows.first, case .object(let allow)? = row.first, case .string(let data)? = allow["callback_data"] else {
            Issue.record("No buttons: \(question)")
            return
        }
        telegram.push(FakeTelegram.press(data, chat: 8))   // another chat's press doesn't count
        telegram.push(FakeTelegram.press(data, chat: 7))
        try await until { texts(telegram, to: 7).count == 2 }
        // The second question: press Deny on it.
        let ask = try #require(telegram.calls("sendMessage").last)
        guard case .object(let markup2)? = ask["reply_markup"], case .array(let rows2)? = markup2["inline_keyboard"],
              case .array(let row2)? = rows2.first, case .object(let deny)? = row2.last, case .string(let denyData)? = deny["callback_data"] else {
            Issue.record("No buttons on the second question")
            return
        }
        telegram.push(FakeTelegram.press(denyData, chat: 7))
        try await until { texts(telegram, to: 7).count == 3 }
        #expect(texts(telegram, to: 7).last == "allow then deny")
        #expect(telegram.calls("editMessageText").count == 2)
    }

    @Test func longAnswersAreCutAtLineEnds() {
        let text = String(repeating: "a", count: 30) + "\n" + String(repeating: "b", count: 30)
        #expect(TelegramBot.pieces(text, limit: 40) == [String(repeating: "a", count: 30), String(repeating: "b", count: 30)])
        #expect(TelegramBot.pieces("short") == ["short"])
    }
}
