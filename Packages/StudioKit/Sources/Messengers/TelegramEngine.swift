import AgentKit
import Foundation
import Synchronization

/// Telegram's Bot API over HTTPS (core.telegram.org/bots/api): updates by long polling, plain text, buttons as an
/// inline keyboard.
public final class TelegramEngine: MessengerEngine {
    public let kind = MessengerKind.telegram
    public let textLimit = 4096

    let token: String
    let transport: HTTPTransport
    /// How long one poll waits for an update, in seconds.
    let wait: Int
    /// The next update to take: kept across reconnections so none is answered twice.
    private let offset = Mutex<Int?>(nil)

    public init(token: String, transport: HTTPTransport? = nil, wait: Int = 50) {
        self.token = token
        self.transport = transport ?? HTTP.session
        self.wait = wait
    }

    /// Calls `method` with `parameters` and gives back its `result`.
    func call(_ method: String, _ parameters: [String: JSONValue] = [:], timeout: TimeInterval = 30) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "https://api.telegram.org/bot\(token)/\(method)")!, timeoutInterval: timeout + 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = JSONValue.object(parameters).json()
        let (_, data) = try await transport(request)
        guard let reply = Messenger.object(data) else { throw MessengerError("Telegram answered with something that isn’t JSON.") }
        guard case .bool(true)? = reply["ok"] else {
            var description = "Telegram refused \(method)."
            if case .string(let text)? = reply["description"] { description = text }
            let refused = reply["error_code"] == .number(401) || reply["error_code"] == .number(404)
            throw MessengerError(refused ? "Telegram doesn’t know this token." : description, refused: refused)
        }
        return reply["result"] ?? .null
    }

    public func connect() async throws -> String {
        guard case .object(let me) = try await call("getMe"), case .string(let name)? = me["username"] else {
            throw MessengerError("Telegram didn’t say who the bot is.")
        }
        return "@" + name
    }

    public func events() -> AsyncThrowingStream<MessengerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let polling = Task {
                do {
                    while !Task.isCancelled {
                        var parameters: [String: JSONValue] = [
                            "timeout": .number(Double(wait)),
                            "allowed_updates": .array([.string("message"), .string("callback_query")]),
                        ]
                        if let next = offset.withLock({ $0 }) { parameters["offset"] = .number(Double(next)) }
                        guard case .array(let items) = try await call("getUpdates", parameters, timeout: TimeInterval(wait)) else { continue }
                        for item in items {
                            guard case .object(let update) = item, case .number(let id)? = update["update_id"] else { continue }
                            offset.withLock { $0 = Int(id) + 1 }
                            if let event = Self.parse(update) { continuation.yield(event) }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in polling.cancel() }
        }
    }

    static func parse(_ update: [String: JSONValue]) -> MessengerEvent? {
        if case .object(let message)? = update["message"], case .string(let text)? = message["text"],
           case .object(let chat)? = message["chat"], case .number(let chatID)? = chat["id"] {
            var from = ""
            if case .object(let sender)? = message["from"] {
                if case .string(let first)? = sender["first_name"] { from = first }
                if case .string(let last)? = sender["last_name"] { from += " " + last }
                if case .string(let user)? = sender["username"] { from += (from.isEmpty ? "@" : " (@") + user + (from.isEmpty ? "" : ")") }
            }
            return .message(chat: String(Int64(chatID)), from: from.trimmingCharacters(in: .whitespaces), text: text,
                            direct: chat["type"] == .string("private"))
        }
        if case .object(let query)? = update["callback_query"], case .string(let id)? = query["id"],
           case .string(let data)? = query["data"], case .object(let message)? = query["message"],
           case .number(let messageID)? = message["message_id"],
           case .object(let chat)? = message["chat"], case .number(let chatID)? = chat["id"] {
            return .button(id: id, chat: String(Int64(chatID)), message: String(Int(messageID)), data: data)
        }
        return nil
    }

    static func number(_ id: String) -> JSONValue { .number(Double(Int64(id) ?? 0)) }

    public func send(_ text: String, to chat: String, buttons: [MessengerButton]) async throws -> String {
        var parameters: [String: JSONValue] = ["chat_id": Self.number(chat), "text": .string(String(text.prefix(textLimit)))]
        if !buttons.isEmpty {
            parameters["reply_markup"] = .object(["inline_keyboard": .array([.array(buttons.map {
                .object(["text": .string($0.title), "callback_data": .string($0.data)])
            })])])
        }
        guard case .object(let message) = try await call("sendMessage", parameters), case .number(let id)? = message["message_id"] else {
            throw MessengerError("Telegram didn’t say which message it sent.")
        }
        return String(Int(id))
    }

    public func edit(_ message: String, in chat: String, text: String) async throws {
        _ = try await call("editMessageText", ["chat_id": Self.number(chat), "message_id": Self.number(message),
                                               "text": .string(String(text.prefix(textLimit)))])
    }

    public func acknowledge(_ press: String) async throws {
        _ = try await call("answerCallbackQuery", ["callback_query_id": .string(press)])
    }

    public func typing(in chat: String) async throws {
        _ = try await call("sendChatAction", ["chat_id": Self.number(chat), "action": .string("typing")])
    }
}
