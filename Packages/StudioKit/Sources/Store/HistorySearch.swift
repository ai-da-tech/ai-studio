import Foundation
import GRDB

/// A chat or a task where the words searched for were said.
public struct HistoryHit: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case chat, task
    }

    public var kind: Kind
    /// The chat's or the task's ID.
    public var id: UUID
    /// The task's project; nil for a chat.
    public var projectID: UUID?
    /// The chat's or the task's title.
    public var title: String
    /// The best matching passage, the words found between `HistorySearch.matchStart` and `matchEnd`.
    public var snippet: String
    /// When the matching turn, note or comment was written.
    public var date: Date

    public init(kind: Kind, id: UUID, projectID: UUID?, title: String, snippet: String, date: Date) {
        self.kind = kind
        self.id = id
        self.projectID = projectID
        self.title = title
        self.snippet = snippet
        self.date = date
    }
}

/// Full-text search over what was said in chats and on tasks: chat turns and titles, tasks' titles and details,
/// agents' turns on them, hand-off and passing-on notes, and the trackers' comments.
///
/// Triggers on the chat and task tables keep `historyText` — one row of plain text per turn, entry, chat or task —
/// in step with every write, and GRDB's own triggers keep the FTS5 index `historySearch` in step with it.
public struct HistorySearch: Sendable {
    let writer: any DatabaseWriter

    /// Marks the start of a found word in a snippet.
    public static let matchStart = "\u{E000}"
    /// Marks its end.
    public static let matchEnd = "\u{E001}"

    /// The chats and tasks where every word of `text` is found — a word also as the start of a longer one —
    /// best match first, each once with its best passage.
    public func search(_ text: String, limit: Int = 100, projectID: UUID? = nil, excluding: UUID? = nil) throws -> [HistoryHit] {
        guard limit > 0 else { return [] }
        guard let pattern = Self.pattern(for: text) else { return [] }
        return try writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT historyText.kind, historyText.ownerID, historyText.at,
                       snippet(historySearch, 0, ?, ?, '…', 16) AS snippet,
                       chat.title AS chatTitle, task.title AS taskTitle, task.projectID
                FROM historySearch
                JOIN historyText ON historyText.id = historySearch.rowid
                LEFT JOIN chat ON historyText.kind = 'chat' AND chat.id = historyText.ownerID
                LEFT JOIN task ON historyText.kind = 'task' AND task.id = historyText.ownerID
                WHERE historySearch MATCH ?
                  AND (? IS NULL OR task.projectID = ?)
                  AND (? IS NULL OR historyText.ownerID <> ?)
                ORDER BY bm25(historySearch)
                LIMIT ?
                """, arguments: [Self.matchStart, Self.matchEnd, pattern, projectID, projectID, excluding, excluding, min(limit, 10000) * 10])
            var hits: [HistoryHit] = []
            var seen: Set<UUID> = []
            for row in rows {
                guard let kind = HistoryHit.Kind(rawValue: row["kind"]), let id: UUID = row["ownerID"], !seen.contains(id) else { continue }
                // A row whose chat or task is gone (none should be) is left out.
                guard let title: String = kind == .chat ? row["chatTitle"] : row["taskTitle"] else { continue }
                seen.insert(id)
                hits.append(HistoryHit(kind: kind, id: id, projectID: row["projectID"], title: title, snippet: row["snippet"] ?? "", date: row["at"]))
                if hits.count == limit { break }
            }
            return hits
        }
    }

    /// The FTS5 query for what the user typed: each word, as a prefix, must be there; nil when there are none.
    static func pattern(for text: String) -> String? {
        let words = text.split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    // MARK: - The index

    /// A task entry's searchable text, as SQL over the `kind` JSON of the row `row` (`new` or `old` in a trigger):
    /// a turn's question and answer, a hand-off's or passing-on's note, a tracker comment with its author.
    private static func entryText(_ row: String) -> String {
        """
        CASE
            WHEN NOT json_valid(\(row).kind) THEN ''
            WHEN json_type(\(row).kind, '$.turn') IS NOT NULL
                THEN coalesce(json_extract(\(row).kind, '$.turn.prompt'), '') || char(10) || coalesce(json_extract(\(row).kind, '$.turn.answer'), '')
            WHEN json_type(\(row).kind, '$.handOff') IS NOT NULL THEN coalesce(json_extract(\(row).kind, '$.handOff.note'), '')
            WHEN json_type(\(row).kind, '$.passedOn') IS NOT NULL THEN coalesce(json_extract(\(row).kind, '$.passedOn.note'), '')
            WHEN json_type(\(row).kind, '$.trackerComment') IS NOT NULL
                THEN coalesce(json_extract(\(row).kind, '$.trackerComment.author'), '') || ': ' || coalesce(json_extract(\(row).kind, '$.trackerComment.text'), '')
            ELSE ''
        END
        """
    }

    private static let chatTurnText = "new.prompt || char(10) || new.answer"
    private static let taskText = "new.title || char(10) || new.details"

    /// Creates the index with the triggers that keep it, and indexes what is already there.
    static func migrate(_ db: Database) throws {
        try db.create(table: "historyText") { table in
            table.autoIncrementedPrimaryKey("id")
            // The chat turn's, task entry's, chat's or task's ID: one row each.
            table.column("sourceID", .blob).notNull().unique()
            table.column("kind", .text).notNull()
            // The chat or the task it belongs to.
            table.column("ownerID", .blob).notNull().indexed()
            table.column("at", .datetime).notNull()
            table.column("body", .text).notNull()
        }
        try db.create(virtualTable: "historySearch", using: FTS5()) { table in
            table.synchronize(withTable: "historyText")
            // Russian and English alike: letters of any script, their case folded, and Latin diacritics (é as e).
            table.tokenizer = .unicode61(diacritics: .remove)
            // Words typed in part are searched as prefixes: these keep short ones quick.
            table.prefixes = [2, 3]
            table.column("body")
        }
        let entryText = entryText("new")
        try db.execute(sql: """
            CREATE TRIGGER historyText_chatTurn_ai AFTER INSERT ON chatTurn BEGIN
                INSERT INTO historyText(sourceID, kind, ownerID, at, body) VALUES (new.id, 'chat', new.chatID, new.at, \(chatTurnText));
            END;
            CREATE TRIGGER historyText_chatTurn_au AFTER UPDATE ON chatTurn BEGIN
                DELETE FROM historyText WHERE sourceID = old.id;
                INSERT INTO historyText(sourceID, kind, ownerID, at, body) VALUES (new.id, 'chat', new.chatID, new.at, \(chatTurnText));
            END;
            CREATE TRIGGER historyText_chatTurn_ad AFTER DELETE ON chatTurn BEGIN
                DELETE FROM historyText WHERE sourceID = old.id;
            END;

            CREATE TRIGGER historyText_chat_ai AFTER INSERT ON chat BEGIN
                INSERT INTO historyText(sourceID, kind, ownerID, at, body) VALUES (new.id, 'chat', new.id, new.createdAt, new.title);
            END;
            CREATE TRIGGER historyText_chat_au AFTER UPDATE OF title ON chat WHEN old.title IS NOT new.title BEGIN
                UPDATE historyText SET body = new.title WHERE sourceID = new.id;
            END;
            CREATE TRIGGER historyText_chat_ad AFTER DELETE ON chat BEGIN
                DELETE FROM historyText WHERE ownerID = old.id;
            END;

            CREATE TRIGGER historyText_task_ai AFTER INSERT ON task BEGIN
                INSERT INTO historyText(sourceID, kind, ownerID, at, body) VALUES (new.id, 'task', new.id, new.createdAt, \(taskText));
            END;
            CREATE TRIGGER historyText_task_au AFTER UPDATE OF title, details ON task
                WHEN old.title IS NOT new.title OR old.details IS NOT new.details BEGIN
                UPDATE historyText SET body = \(taskText) WHERE sourceID = new.id;
            END;
            CREATE TRIGGER historyText_task_ad AFTER DELETE ON task BEGIN
                DELETE FROM historyText WHERE ownerID = old.id;
            END;

            CREATE TRIGGER historyText_taskEntry_ai AFTER INSERT ON taskEntry BEGIN
                INSERT INTO historyText(sourceID, kind, ownerID, at, body)
                    SELECT new.id, 'task', new.taskID, new.at, body FROM (SELECT \(entryText) AS body) WHERE trim(body) <> '';
            END;
            CREATE TRIGGER historyText_taskEntry_au AFTER UPDATE ON taskEntry BEGIN
                DELETE FROM historyText WHERE sourceID = old.id;
                INSERT INTO historyText(sourceID, kind, ownerID, at, body)
                    SELECT new.id, 'task', new.taskID, new.at, body FROM (SELECT \(entryText) AS body) WHERE trim(body) <> '';
            END;
            CREATE TRIGGER historyText_taskEntry_ad AFTER DELETE ON taskEntry BEGIN
                DELETE FROM historyText WHERE sourceID = old.id;
            END;
            """)
        // What was said before the index: GRDB's triggers put each row into it as it goes in.
        let oldEntryText = Self.entryText("taskEntry")
        try db.execute(sql: """
            INSERT INTO historyText(sourceID, kind, ownerID, at, body) SELECT id, 'chat', id, createdAt, title FROM chat;
            INSERT INTO historyText(sourceID, kind, ownerID, at, body)
                SELECT id, 'chat', chatID, at, prompt || char(10) || answer FROM chatTurn;
            INSERT INTO historyText(sourceID, kind, ownerID, at, body) SELECT id, 'task', id, createdAt, title || char(10) || details FROM task;
            INSERT INTO historyText(sourceID, kind, ownerID, at, body)
                SELECT id, 'task', taskID, at, body FROM (SELECT id, taskID, at, \(oldEntryText) AS body FROM taskEntry) WHERE trim(body) <> '';
            """)
    }
}
