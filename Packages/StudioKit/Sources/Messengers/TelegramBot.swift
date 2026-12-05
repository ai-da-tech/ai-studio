import AgentKit
import Foundation

/// What came to the bot: a message in a chat, or a press on one of the buttons under its own message.
public enum TelegramUpdate: Sendable, Equatable {
    case message(chat: Int64, from: String, text: String)
    case button(id: String, chat: Int64, message: Int, data: String)
}

public struct TelegramError: LocalizedError {
    public let message: String
    /// Telegram's code: 401 for a token it doesn't know, 409 when something else takes the bot's updates.
    public let code: Int?
    public init(_ message: String, code: Int? = nil) {
        self.message = message
        self.code = code
    }
    public var errorDescription: String? { message }
}

/// Telegram's Bot API over HTTPS (core.telegram.org/bots/api): the bot's updates by long polling, its messages
/// and buttons. Plain text only, so nothing an agent writes is read as markup.
public struct TelegramBot: Sendable {
    /// Sends a request and gives back the body; the URL carries the token, so it is never shown.
    public typealias Transport = @Sendable (URLRequest) async throws -> Data

    /// Telegram's limit for one message's text.
    public static let messageLimit = 4096

    let token: String
    let transport: Transport

    public init(token: String, transport: Transport? = nil) {
        self.token = token
        self.transport = transport ?? { request in
            do {
                return try await URLSession.shared.data(for: request).0
            } catch let error as URLError {
                // URLSession's errors keep the URL, and with it the token: only the reason goes on.
                throw TelegramError(error.localizedDescription)
            }
        }
    }

    /// Calls `method` with `parameters` and gives back its `result`.
    func call(_ method: String, _ parameters: [String: JSONValue] = [:], wait: TimeInterval = 30) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "https://api.telegram.org/bot\(token)/\(method)")!, timeoutInterval: wait + 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = JSONValue.object(parameters).json()
        let data = try await transport(request)
        guard case .object(let reply)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw TelegramError("Telegram answered with something that isn’t JSON.")
        }
        guard case .bool(true)? = reply["ok"] else {
            var code: Int?
            if case .number(let number)? = reply["error_code"] { code = Int(number) }
            var description = "Telegram refused \(method)."
            if case .string(let text)? = reply["description"] { description = text }
            throw TelegramError(description, code: code)
        }
        return reply["result"] ?? .null
    }

    /// The bot's username.
    public func name() async throws -> String {
        guard case .object(let me) = try await call("getMe"), case .string(let name)? = me["username"] else {
            throw TelegramError("Telegram didn’t say who the bot is.")
        }
        return name
    }

    /// Updates after `offset`, waiting up to `wait` seconds for one; each one's id comes with it, to pass the
    /// next as `offset` so it isn't sent again.
    public func updates(after offset: Int?, wait: Int = 50) async throws -> [(id: Int, update: TelegramUpdate?)] {
        var parameters: [String: JSONValue] = [
            "timeout": .number(Double(wait)),
            "allowed_updates": .array([.string("message"), .string("callback_query")]),
        ]
        if let offset { parameters["offset"] = .number(Double(offset)) }
        guard case .array(let items) = try await call("getUpdates", parameters, wait: TimeInterval(wait)) else { return [] }
        return items.compactMap { item in
            guard case .object(let update) = item, case .number(let id)? = update["update_id"] else { return nil }
            return (Int(id), Self.parse(update))
        }
    }

    static func parse(_ update: [String: JSONValue]) -> TelegramUpdate? {
        if case .object(let message)? = update["message"], case .string(let text)? = message["text"],
           case .object(let chat)? = message["chat"], case .number(let chatID)? = chat["id"] {
            var from = ""
            if case .object(let sender)? = message["from"] {
                if case .string(let first)? = sender["first_name"] { from = first }
                if case .string(let last)? = sender["last_name"] { from += " " + last }
                if case .string(let user)? = sender["username"] { from += (from.isEmpty ? "@" : " (@") + user + (from.isEmpty ? "" : ")") }
            }
            return .message(chat: Int64(chatID), from: from.trimmingCharacters(in: .whitespaces), text: text)
        }
        if case .object(let query)? = update["callback_query"], case .string(let id)? = query["id"],
           case .string(let data)? = query["data"], case .object(let message)? = query["message"],
           case .number(let messageID)? = message["message_id"],
           case .object(let chat)? = message["chat"], case .number(let chatID)? = chat["id"] {
            return .button(id: id, chat: Int64(chatID), message: Int(messageID), data: data)
        }
        return nil
    }

    /// Sends `text` to `chat`, with rows of buttons as (title, data); gives back the message's id.
    @discardableResult
    public func send(_ text: String, to chat: Int64, buttons: [[(String, String)]] = []) async throws -> Int {
        var parameters: [String: JSONValue] = ["chat_id": .number(Double(chat)), "text": .string(String(text.prefix(Self.messageLimit)))]
        if !buttons.isEmpty {
            parameters["reply_markup"] = .object(["inline_keyboard": .array(buttons.map { row in
                .array(row.map { .object(["text": .string($0.0), "callback_data": .string($0.1)]) })
            })])
        }
        guard case .object(let message) = try await call("sendMessage", parameters), case .number(let id)? = message["message_id"] else {
            throw TelegramError("Telegram didn’t say which message it sent.")
        }
        return Int(id)
    }

    /// Replaces a message's text, and with it its buttons.
    public func edit(_ message: Int, in chat: Int64, text: String) async throws {
        _ = try await call("editMessageText", ["chat_id": .number(Double(chat)), "message_id": .number(Double(message)),
                                               "text": .string(String(text.prefix(Self.messageLimit)))])
    }

    /// Tells Telegram a button press was taken, so the button stops spinning.
    public func answerButton(_ id: String, text: String? = nil) async throws {
        var parameters: [String: JSONValue] = ["callback_query_id": .string(id)]
        if let text { parameters["text"] = .string(text) }
        _ = try await call("answerCallbackQuery", parameters)
    }

    /// Shows "typing…" in the chat for a few seconds.
    public func typing(in chat: Int64) async throws {
        _ = try await call("sendChatAction", ["chat_id": .number(Double(chat)), "action": .string("typing")])
    }

    /// `text` in pieces Telegram takes, cut at paragraph or line ends where it can.
    public static func pieces(_ text: String, limit: Int = messageLimit) -> [String] {
        var rest = Substring(text)
        var pieces: [String] = []
        while rest.count > limit {
            let window = rest.prefix(limit)
            let cut = window.range(of: "\n\n", options: .backwards).map(\.upperBound)
                ?? window.range(of: "\n", options: .backwards).map(\.upperBound)
                ?? window.endIndex
            let piece = rest[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { pieces.append(piece) }
            rest = rest[cut...]
        }
        let last = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty || pieces.isEmpty { pieces.append(last) }
        return pieces
    }
}
