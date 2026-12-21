import AgentKit
import Foundation

/// The messengers AI Studio's agents answer in; each has its engine.
public enum MessengerKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case telegram
    case discord

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .telegram: "Telegram"
        case .discord: "Discord"
        }
    }

    /// The engine for a bot of this messenger with `token`: the one place that knows the engines.
    public func engine(token: String, transport: HTTPTransport? = nil) -> any MessengerEngine {
        switch self {
        case .telegram: TelegramEngine(token: token, transport: transport)
        case .discord: DiscordEngine(token: token, transport: transport)
        }
    }
}

/// What came to a bot: a message in a chat, or a press on a button under one of its own messages.
public enum MessengerEvent: Sendable, Equatable {
    /// `direct` for a chat with one person, not a group or a server's channel.
    case message(chat: String, from: String, text: String, direct: Bool)
    /// `id` is what the engine needs to acknowledge the press.
    case button(id: String, chat: String, message: String, data: String)
}

public struct MessengerButton: Sendable, Equatable {
    public enum Style: Sendable { case primary, danger }
    public let title: String
    public let data: String
    public let style: Style

    public init(_ title: String, data: String, style: Style = .primary) {
        self.title = title
        self.data = data
        self.style = style
    }
}

public struct MessengerError: LocalizedError {
    public let message: String
    /// The messenger doesn't take the bot's token: trying again won't help.
    public let refused: Bool

    public init(_ message: String, refused: Bool = false) {
        self.message = message
        self.refused = refused
    }

    public var errorDescription: String? { message }
}

/// Sends a request and gives back the status and body. The engines' URLs or headers carry their tokens, so a
/// transport never shows a request.
public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Int, Data)

public enum HTTP {
    /// URLSession, its errors cut to the reason: they would keep the URL, and some URLs hold a token.
    public static let session: HTTPTransport = { request in
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch let error as URLError {
            throw MessengerError(error.localizedDescription)
        }
    }
}

/// A messenger as the gateway sees it: a bot that connects, hears what is written to it, and writes back — plain
/// text, buttons under a message, the message changed later. Each messenger's engine does it its own way; what is
/// the same for all is here once.
public protocol MessengerEngine: Sendable {
    var kind: MessengerKind { get }
    /// The longest text one message takes.
    var textLimit: Int { get }

    /// Checks the token and gives the bot's name.
    func connect() async throws -> String
    /// What comes to the bot, until it fails or the messenger asks to connect again (the stream ends).
    func events() -> AsyncThrowingStream<MessengerEvent, any Error>
    /// Writes `text` to `chat` with buttons under it; gives the message's id.
    @discardableResult
    func send(_ text: String, to chat: String, buttons: [MessengerButton]) async throws -> String
    /// Replaces a message's text; its buttons go.
    func edit(_ message: String, in chat: String, text: String) async throws
    /// Tells the messenger a press was taken.
    func acknowledge(_ press: String) async throws
    /// Shows that the bot is writing.
    func typing(in chat: String) async throws
}

extension MessengerEngine {
    public func send(_ text: String, to chat: String) async throws -> String {
        try await send(text, to: chat, buttons: [])
    }

    public func typing(in chat: String) async throws {}

    /// `text` in pieces this messenger takes, cut at paragraph or line ends where it can.
    public func pieces(_ text: String) -> [String] { Messenger.pieces(text, limit: textLimit) }
}

public enum Messenger {
    public static func pieces(_ text: String, limit: Int) -> [String] {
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

    /// A JSON reply's object, or nil.
    static func object(_ data: Data) -> [String: JSONValue]? {
        guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return object
    }
}

/// One bot the user connected: which messenger, the chats it answers, whether changes are asked for. Its token is
/// kept apart, in the keychain, under `tokenAccount`.
public struct MessengerConnection: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: MessengerKind
    public var name: String
    /// The chats allowed: Telegram's chat ids, Discord's channel ids.
    public var chats: [String]
    /// Changes asked for in the chat with Allow and Deny; otherwise declined, the agent only reading.
    public var asks: Bool
    public var isEnabled: Bool

    public init(id: UUID = UUID(), kind: MessengerKind, name: String = "", chats: [String] = [], asks: Bool = false, isEnabled: Bool = true) {
        self.id = id
        self.kind = kind
        self.name = name
        self.chats = chats
        self.asks = asks
        self.isEnabled = isEnabled
    }

    public var tokenAccount: String { "messenger-\(id.uuidString)" }
    public var projectID: UUID?

    /// Ids written separated by commas or spaces.
    public static func chats(from text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { seen.insert($0).inserted }
    }
}
