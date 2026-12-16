import Foundation
import GRDB

/// A call or meeting AI Studio listened to: when, what was said by whom, and what came of it.
public struct Meeting: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    /// The language it was transcribed in, such as `ru_RU`.
    public var locale: String
    /// What an agent made of it: decisions, action items; empty until then.
    public var summary: String
    /// The project it belongs to, if one was picked: where its tasks go first.
    public var projectID: UUID?
    /// What the call is about, in the user's words, for better hints: "a job interview for an iOS role".
    public var topic: String
    /// What the agent hinted during the call, oldest first.
    public var hints: [MeetingHint]

    public init(id: UUID = UUID(), title: String, startedAt: Date = .now, locale: String, projectID: UUID? = nil,
                topic: String = "", hints: [MeetingHint] = []) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.locale = locale
        self.summary = ""
        self.projectID = projectID
        self.topic = topic
        self.hints = hints
    }

    public var isRecording: Bool { endedAt == nil }
}

/// A hint an agent gave during a call: on what was said last, or on words the user selected (`quote`).
public struct MeetingHint: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var text: String
    public var quote: String?
    public var at: Date

    public init(id: UUID = UUID(), text: String, quote: String? = nil, at: Date = .now) {
        self.id = id
        self.text = text
        self.quote = quote
        self.at = at
    }
}

/// One finished stretch of speech in a meeting.
public struct MeetingLine: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var meetingID: UUID
    /// `me` or `others`.
    public var speaker: String
    public var text: String
    /// Seconds from the meeting's start.
    public var start: Double
    public var end: Double

    public init(id: UUID = UUID(), meetingID: UUID, speaker: String, text: String, start: Double, end: Double) {
        self.id = id
        self.meetingID = meetingID
        self.speaker = speaker
        self.text = text
        self.start = start
        self.end = end
    }
}

extension Meeting: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting"
}

extension MeetingLine: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meetingLine"
}

extension Meeting {
    /// The transcript as an agent reads it: who said what, in order, with the minute.
    public static func transcript(_ lines: [MeetingLine], me: String = "Me", others: String = "Others") -> String {
        lines.sorted { $0.start < $1.start }.map { line in
            let minute = Int(line.start) / 60, second = Int(line.start) % 60
            return String(format: "[%02d:%02d] ", minute, second) + (line.speaker == "me" ? me : others) + ": " + line.text
        }.joined(separator: "\n")
    }
}

/// Meetings and their transcripts.
public struct MeetingStore: Sendable {
    let writer: any DatabaseWriter

    @discardableResult
    public func add(_ meeting: Meeting) throws -> Meeting {
        try writer.write { db in try meeting.insertAndFetch(db) }
    }

    public func update(_ meeting: Meeting) throws {
        try writer.write { db in try meeting.update(db) }
    }

    public func remove(_ id: Meeting.ID) throws {
        _ = try writer.write { db in try Meeting.deleteOne(db, key: id) }
    }

    public func append(_ line: MeetingLine) throws {
        try writer.write { db in try line.insert(db) }
    }

    public func meeting(_ id: Meeting.ID) throws -> Meeting? {
        try writer.read { db in try Meeting.fetchOne(db, key: id) }
    }

    public func lines(of id: Meeting.ID) throws -> [MeetingLine] {
        try writer.read { db in try MeetingLine.filter(Column("meetingID") == id).order(Column("start")).fetchAll(db) }
    }

    /// Meetings left recording when AI Studio quit end where their last line did.
    @discardableResult
    public func closeUnfinished() throws -> Int {
        try writer.write { db in
            let open = try Meeting.filter(Column("endedAt") == nil).fetchAll(db)
            for var meeting in open {
                let last = try MeetingLine.filter(Column("meetingID") == meeting.id).order(Column("end").desc).fetchOne(db)
                meeting.endedAt = meeting.startedAt.addingTimeInterval(last?.end ?? 0)
                try meeting.update(db)
            }
            return open.count
        }
    }

    /// Newest first, now and after every change.
    public func changes() -> AsyncValueObservation<[Meeting]> {
        ValueObservation.tracking { db in try Meeting.order(Column("startedAt").desc).fetchAll(db) }.values(in: writer)
    }

    public func lineChanges(of id: Meeting.ID) -> AsyncValueObservation<[MeetingLine]> {
        ValueObservation.tracking { db in try MeetingLine.filter(Column("meetingID") == id).order(Column("start")).fetchAll(db) }.values(in: writer)
    }
}
