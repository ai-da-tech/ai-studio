import AgentKit
import Foundation
import Synchronization
import Testing
@testable import Messengers

/// An HTTP server in memory: answers by path, keeps the requests.
final class FakeHTTP: Sendable {
    let requests = Mutex<[URLRequest]>([])
    let answer: @Sendable (URLRequest) -> (Int, JSONValue)

    init(answer: @escaping @Sendable (URLRequest) -> (Int, JSONValue)) { self.answer = answer }

    var transport: HTTPTransport {
        { request in
            self.requests.withLock { $0.append(request) }
            let (status, body) = self.answer(request)
            return (status, body.json())
        }
    }

    func body(_ index: Int) -> [String: JSONValue] {
        let data = requests.withLock { $0[index].httpBody } ?? Data()
        return Messenger.object(data) ?? [:]
    }
}

@Suite struct TelegramEngineTests {
    @Test func messagesButtonsAndARefusedToken() async throws {
        #expect(TelegramEngine.parse(["message": .object(["text": .string("hi"), "chat": .object(["id": .number(5), "type": .string("private")]),
                                                         "from": .object(["first_name": .string("Ann"), "username": .string("ann")])])])
                == .message(chat: "5", from: "Ann (@ann)", text: "hi", direct: true))
        #expect(TelegramEngine.parse(["callback_query": .object(["id": .string("q"), "data": .string("allow:1"),
                                                                "message": .object(["message_id": .number(3), "chat": .object(["id": .number(-100)])])])])
                == .button(id: "q", chat: "-100", message: "3", data: "allow:1"))

        let http = FakeHTTP { _ in (200, .object(["ok": .bool(true), "result": .object(["message_id": .number(42)])])) }
        let engine = MessengerKind.telegram.engine(token: "t", transport: http.transport)
        let id = try await engine.send("question", to: "5", buttons: [MessengerButton("Allow", data: "allow:1")])
        #expect(id == "42")
        #expect(http.requests.withLock { $0[0].url?.lastPathComponent } == "sendMessage")
        #expect(http.body(0)["chat_id"] == .number(5))

        let refusing = FakeHTTP { _ in (401, .object(["ok": .bool(false), "error_code": .number(401), "description": .string("Unauthorized")])) }
        await #expect(throws: MessengerError.self) { try await MessengerKind.telegram.engine(token: "t", transport: refusing.transport).connect() }
    }
}

@Suite struct DiscordEngineTests {
    @Test func dispatchesBecomeEventsAndBotsAreIgnored() {
        let message: [String: JSONValue] = ["op": .number(0), "t": .string("MESSAGE_CREATE"), "d": .object([
            "channel_id": .string("111"), "guild_id": .string("9"), "content": .string("hi"),
            "author": .object(["username": .string("ann"), "global_name": .string("Ann")]),
        ])]
        #expect(DiscordEngine.parse(message) == .message(chat: "111", from: "Ann (ann)", text: "hi", direct: false))
        var fromBot = message
        fromBot["d"] = .object(["channel_id": .string("111"), "content": .string("hi"), "author": .object(["username": .string("b"), "bot": .bool(true)])])
        #expect(DiscordEngine.parse(fromBot) == nil)
        let press: [String: JSONValue] = ["op": .number(0), "t": .string("INTERACTION_CREATE"), "d": .object([
            "type": .number(3), "id": .string("55"), "token": .string("tok"), "channel_id": .string("111"),
            "message": .object(["id": .string("77")]), "data": .object(["custom_id": .string("deny:1")]),
        ])]
        #expect(DiscordEngine.parse(press) == .button(id: "55/tok", chat: "111", message: "77", data: "deny:1"))
        guard case .object(let identify) = DiscordEngine.identify(token: "t"), case .object(let data)? = identify["d"] else {
            Issue.record("No identify")
            return
        }
        #expect(data["intents"] == .number(Double(1 << 9 | 1 << 12 | 1 << 15)))
    }

    @Test func sendsWithButtonsAndAcknowledgesPresses() async throws {
        let http = FakeHTTP { request in
            request.url!.path.hasSuffix("/messages") ? (200, .object(["id": .string("900")])) : (204, .null)
        }
        let engine = MessengerKind.discord.engine(token: "secret", transport: http.transport)
        #expect(try await engine.send("ok?", to: "111", buttons: [MessengerButton("Allow", data: "allow:1"), MessengerButton("Deny", data: "deny:1", style: .danger)]) == "900")
        try await engine.acknowledge("55/tok")
        let (first, second) = http.requests.withLock { ($0[0], $0[1]) }
        #expect(first.url?.absoluteString == "https://discord.com/api/v10/channels/111/messages")
        #expect(first.value(forHTTPHeaderField: "Authorization") == "Bot secret")
        guard case .array(let rows)? = http.body(0)["components"], case .object(let row)? = rows.first, case .array(let buttons)? = row["components"],
              case .object(let deny)? = buttons.last else {
            Issue.record("No buttons")
            return
        }
        #expect(deny["style"] == .number(4))
        #expect(second.url?.absoluteString == "https://discord.com/api/v10/interactions/55/tok/callback")
        #expect(http.body(1)["type"] == .number(6))
        #expect(engine.pieces(String(repeating: "a", count: 2500)).count == 2)
    }
}
