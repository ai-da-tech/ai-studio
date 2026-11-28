import Foundation
import GRDB

/// A conversation outside projects: with any agent, on this Mac, kept between launches.
public struct Chat: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var title: String
    /// The handle of the agent answering, without `@`.
    public var agentID: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), title: String, agentID: String = "default", createdAt: Date = .now) {
        self.id = id
        self.title = title
        self.agentID = agentID
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }

    /// A title from the first question: its first line, cut short.
    public static func title(from question: String) -> String {
        let line = question.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first.map(String.init) ?? ""
        return line.count > 60 ? String(line.prefix(60)).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}

/// One question in a chat and how the agent answered it.
public struct ChatTurn: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var chatID: UUID
    public var agentID: String
    public var prompt: String
    public var answer: String
    /// Its tool calls, such as `read_file ~/notes.md`.
    public var steps: [String]
    public var error: String?
    public var at: Date

    public init(id: UUID = UUID(), chatID: UUID, agentID: String, prompt: String, answer: String, steps: [String] = [], error: String? = nil, at: Date = .now) {
        self.id = id
        self.chatID = chatID
        self.agentID = agentID
        self.prompt = prompt
        self.answer = answer
        self.steps = steps
        self.error = error
        self.at = at
    }
}

extension Chat: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "chat"
}

extension ChatTurn: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "chatTurn"
}

/// The chats and their turns.
public struct ChatStore: Sendable {
    let writer: any DatabaseWriter

    @discardableResult
    public func add(_ chat: Chat) throws -> Chat {
        try writer.write { db in try chat.insertAndFetch(db) }
    }

    public func chat(_ id: Chat.ID) throws -> Chat? {
        try writer.read { db in try Chat.fetchOne(db, key: id) }
    }

    /// Saves the title and the agent.
    public func update(_ chat: Chat) throws {
        try writer.write { db in
            var chat = chat
            chat.updatedAt = .now
            try chat.update(db)
        }
    }

    public func remove(_ id: Chat.ID) throws {
        _ = try writer.write { db in try Chat.deleteOne(db, key: id) }
    }

    /// Keeps a turn, and the chat moves to the top.
    public func append(_ turn: ChatTurn) throws {
        try writer.write { db in
            try turn.insert(db)
            if var chat = try Chat.fetchOne(db, key: turn.chatID) {
                chat.updatedAt = turn.at
                try chat.update(db)
            }
        }
    }

    public func turns(of id: Chat.ID) throws -> [ChatTurn] {
        try writer.read { db in try Self.turns(of: id).fetchAll(db) }
    }

    /// The chats, the latest active first, now and after every change.
    public func changes() -> AsyncValueObservation<[Chat]> {
        ValueObservation.tracking { db in try Chat.order(Column("updatedAt").desc).fetchAll(db) }.values(in: writer)
    }

    public func turnChanges(of id: Chat.ID) -> AsyncValueObservation<[ChatTurn]> {
        ValueObservation.tracking { db in try Self.turns(of: id).fetchAll(db) }.values(in: writer)
    }

    private static func turns(of id: Chat.ID) -> QueryInterfaceRequest<ChatTurn> {
        ChatTurn.filter(Column("chatID") == id).order(Column("at"), Column("rowid"))
    }
}
