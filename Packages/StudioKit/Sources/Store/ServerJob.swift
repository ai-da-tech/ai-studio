import Foundation
import GRDB

/// Work handed to a server to do on its own at a set time, with this Mac off — a deploy at night that checks itself
/// and goes back to the last version when it fails — and what is known of how it went.
public struct ServerJob: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    /// The project it was made in, if any: its automations list it.
    public var projectID: UUID?
    /// The SSH host: a Host of `~/.ssh/config` or an address, with its login when it isn't the config's.
    public var server: String
    public var login: SSHLogin?
    /// Where the commands run, as the server sees it.
    public var folder: String
    public var runAt: Date
    public var deploy: String
    public var check: String
    public var rollback: String
    public var checkTries: Int
    public var checkWait: Int
    public var limitMinutes: Int
    /// What starts it on the server ("systemd", "launchd", "at", "background"); nil until it is there.
    public var scheduler: String?
    /// "scheduled", "running", "succeeded", "rolledBack"… as the server last said; "draft" before it is there.
    public var state: String
    public var startedAt: Date?
    public var finishedAt: Date?
    /// The end of what its commands printed, as last read.
    public var log: String
    public var checkedAt: Date?
    /// Why the server couldn't be asked last time.
    public var problem: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, projectID: UUID?, server: String, login: SSHLogin? = nil, folder: String, runAt: Date,
                deploy: String, check: String = "", rollback: String = "", checkTries: Int = 5, checkWait: Int = 15, limitMinutes: Int = 60,
                createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.projectID = projectID
        self.server = server
        self.login = login
        self.folder = folder
        self.runAt = runAt
        self.deploy = deploy
        self.check = check
        self.rollback = rollback
        self.checkTries = checkTries
        self.checkWait = checkWait
        self.limitMinutes = limitMinutes
        self.state = "draft"
        self.log = ""
        self.createdAt = createdAt
    }
}

extension ServerJob: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "serverJob"
}

public struct ServerJobStore: Sendable {
    let writer: any DatabaseWriter

    /// Persist the intent before contacting SSH. A crash or lost reply leaves a job to reconcile,
    /// and a repeated submit cannot replace the original job or run its command twice.
    public func reserve(_ job: ServerJob) throws {
        var pending = job
        pending.state = "scheduling"
        let record = pending
        try writer.write { db in try record.insert(db) }
    }

    public func save(_ job: ServerJob) throws {
        try writer.write { db in try job.save(db) }
    }

    public func remove(_ id: ServerJob.ID) throws {
        _ = try writer.write { db in try ServerJob.deleteOne(db, key: id) }
    }

    public func all() throws -> [ServerJob] {
        try writer.read { db in try ServerJob.order(Column("runAt").desc).fetchAll(db) }
    }

    /// The jobs, the latest time first, now and after every change.
    public func changes() -> AsyncValueObservation<[ServerJob]> {
        ValueObservation.tracking { db in try ServerJob.order(Column("runAt").desc).fetchAll(db) }.values(in: writer)
    }
}
