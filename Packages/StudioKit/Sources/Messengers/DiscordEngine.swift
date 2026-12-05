import AgentKit
import Foundation
import Synchronization

/// Discord's bot API (discord.com/developers/docs): messages and button presses from its Gateway over a WebSocket,
/// replies through its HTTP API. The bot needs the Message Content intent turned on in the Developer Portal.
public final class DiscordEngine: MessengerEngine {
    public let kind = MessengerKind.discord
    public let textLimit = 2000

    static let api = "https://discord.com/api/v10"
    static let gateway = URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")!
    /// Server messages, direct messages, and their text.
    static let intents = 1 << 9 | 1 << 12 | 1 << 15

    let token: String
    let transport: HTTPTransport

    public init(token: String, transport: HTTPTransport? = nil) {
        self.token = token
        self.transport = transport ?? HTTP.session
    }

    @discardableResult
    func call(_ method: String, _ path: String, _ body: JSONValue? = nil) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: Self.api + path)!, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Bot \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("DiscordBot (https://github.com/ai-da-tech/ai-studio, 1)", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.json()
        }
        let (status, data) = try await transport(request)
        guard (200..<300).contains(status) else {
            if status == 401 { throw MessengerError("Discord doesn’t know this token.", refused: true) }
            var message = "Discord refused \(method) \(path.split(separator: "/").first ?? "") (\(status))."
            if let reply = Messenger.object(data), case .string(let text)? = reply["message"] { message = text }
            throw MessengerError(message)
        }
        return data.isEmpty ? .null : (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    public func connect() async throws -> String {
        guard case .object(let me) = try await call("GET", "/users/@me"), case .string(let name)? = me["username"] else {
            throw MessengerError("Discord didn’t say who the bot is.")
        }
        return name
    }

    /// The Gateway: Hello, then Identify, heartbeats at the interval it asks for, and its dispatches as events.
    /// The stream ends when Discord asks to reconnect; a refused token ends it with an error.
    public func events() -> AsyncThrowingStream<MessengerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let socket = URLSession.shared.webSocketTask(with: Self.gateway)
            let sequence = SequenceNumber()
            let token = token
            let reading = Task {
                var heartbeat: Task<Void, Never>?
                defer { heartbeat?.cancel() }
                socket.resume()
                do {
                    while !Task.isCancelled {
                        let text: String
                        switch try await socket.receive() {
                        case .string(let string): text = string
                        case .data(let data): text = String(decoding: data, as: UTF8.self)
                        @unknown default: continue
                        }
                        guard let payload = Messenger.object(Data(text.utf8)) else { continue }
                        if case .number(let number)? = payload["s"] { sequence.value.withLock { $0 = Int(number) } }
                        switch payload["op"] {
                        case .number(10):
                            guard case .object(let hello)? = payload["d"], case .number(let interval)? = hello["heartbeat_interval"] else { continue }
                            heartbeat = Task {
                                while !Task.isCancelled {
                                    try? await Task.sleep(for: .milliseconds(Int(interval)))
                                    let beat = JSONValue.object(["op": .number(1), "d": sequence.value.withLock { $0 }.map { .number(Double($0)) } ?? .null])
                                    try? await socket.send(.string(String(decoding: beat.json(), as: UTF8.self)))
                                }
                            }
                            try await socket.send(.string(String(decoding: Self.identify(token: token).json(), as: UTF8.self)))
                        case .number(1):
                            let beat = JSONValue.object(["op": .number(1), "d": sequence.value.withLock { $0 }.map { .number(Double($0)) } ?? .null])
                            try await socket.send(.string(String(decoding: beat.json(), as: UTF8.self)))
                        case .number(7), .number(9):
                            // Reconnect, or a session that can't go on: the gateway connects again.
                            socket.cancel(with: .normalClosure, reason: nil)
                            continuation.finish()
                            return
                        case .number(0):
                            if let event = Self.parse(payload) { continuation.yield(event) }
                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    let code = socket.closeCode.rawValue
                    // 4004: authentication failed; 4014: an intent the bot isn't allowed (Message Content off).
                    if code == 4004 {
                        continuation.finish(throwing: MessengerError("Discord doesn’t know this token.", refused: true))
                    } else if code == 4014 {
                        continuation.finish(throwing: MessengerError("Turn on Message Content Intent for the bot in Discord’s Developer Portal (Bot → Privileged Gateway Intents).", refused: true))
                    } else {
                        continuation.finish(throwing: MessengerError("Discord’s gateway closed: \(error.localizedDescription)"))
                    }
                }
            }
            continuation.onTermination = { _ in
                reading.cancel()
                socket.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    static func identify(token: String) -> JSONValue {
        .object(["op": .number(2), "d": .object([
            "token": .string(token),
            "intents": .number(Double(intents)),
            "properties": .object(["os": .string("macos"), "browser": .string("ai-studio"), "device": .string("ai-studio")]),
        ])])
    }

    /// A Gateway dispatch as an event: a message not written by a bot, or a press on a button.
    static func parse(_ payload: [String: JSONValue]) -> MessengerEvent? {
        guard case .object(let data)? = payload["d"] else { return nil }
        switch payload["t"] {
        case .string("MESSAGE_CREATE"):
            guard case .string(let channel)? = data["channel_id"], case .string(let text)? = data["content"], !text.isEmpty,
                  case .object(let author)? = data["author"], author["bot"] != .bool(true) else { return nil }
            var from = ""
            if case .string(let name)? = author["global_name"] { from = name }
            if case .string(let user)? = author["username"] { from += from.isEmpty ? user : " (\(user))" }
            return .message(chat: channel, from: from, text: text, direct: data["guild_id"] == nil)
        case .string("INTERACTION_CREATE"):
            guard data["type"] == .number(3), case .string(let id)? = data["id"], case .string(let token)? = data["token"],
                  case .string(let channel)? = data["channel_id"], case .object(let message)? = data["message"],
                  case .string(let messageID)? = message["id"], case .object(let component)? = data["data"],
                  case .string(let custom)? = component["custom_id"] else { return nil }
            return .button(id: id + "/" + token, chat: channel, message: messageID, data: custom)
        default:
            return nil
        }
    }

    public func send(_ text: String, to chat: String, buttons: [MessengerButton]) async throws -> String {
        var body: [String: JSONValue] = ["content": .string(String(text.prefix(textLimit)))]
        if !buttons.isEmpty {
            body["components"] = .array([.object(["type": .number(1), "components": .array(buttons.map {
                .object(["type": .number(2), "style": .number($0.style == .danger ? 4 : 3), "label": .string($0.title), "custom_id": .string($0.data)])
            })])])
        }
        guard case .object(let message) = try await call("POST", "/channels/\(chat)/messages", .object(body)), case .string(let id)? = message["id"] else {
            throw MessengerError("Discord didn’t say which message it sent.")
        }
        return id
    }

    public func edit(_ message: String, in chat: String, text: String) async throws {
        try await call("PATCH", "/channels/\(chat)/messages/\(message)", .object(["content": .string(String(text.prefix(textLimit))), "components": .array([])]))
    }

    /// Answers the interaction "deferred update": the press is taken, the message is changed by `edit`.
    public func acknowledge(_ press: String) async throws {
        let parts = press.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return }
        try await call("POST", "/interactions/\(parts[0])/\(parts[1])/callback", .object(["type": .number(6)]))
    }

    public func typing(in chat: String) async throws {
        try await call("POST", "/channels/\(chat)/typing")
    }
}

/// The last sequence number the gateway sent, shared by the reader and the heartbeat.
private final class SequenceNumber: Sendable {
    let value = Mutex<Int?>(nil)
}
