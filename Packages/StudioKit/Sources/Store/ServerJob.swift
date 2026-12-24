import Foundation
import GRDB

/// Nil on a job means a single scheduled run, including records from before v42.
public enum ServerTiming: Codable, Hashable, Sendable {
    case immediate
    /// ISO weekdays (Monday = 1). The first run supplies the wall-clock time.
    case weekly(days: Set<Int>, zone: String)

    public var repeats: Bool {
        if case .weekly = self { return true }
        return false
    }

    public static let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    public func calendarExpression(first: Date) -> String? {
        guard case let .weekly(days, zone) = self, !days.isEmpty, days.isSubset(of: 1...7),
              zone.range(of: #"^[A-Za-z0-9_+/-]+$"#, options: .regularExpression) != nil,
              let timeZone = TimeZone(identifier: zone) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let parts = cal.dateComponents([.hour, .minute, .second, .weekday], from: first)
        guard days.contains(((parts.weekday! + 5) % 7) + 1) else { return nil }
        let time = String(format: "%02d:%02d:%02d", parts.hour!, parts.minute!, parts.second!)
        return days.sorted().map { Self.dayNames[$0 - 1] }.joined(separator: ",") + " *-*-* " + time + " " + zone
    }

    public func next(after now: Date, time: Date) -> Date? {
        guard case let .weekly(days, zone) = self, let timeZone = TimeZone(identifier: zone) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        var match = cal.dateComponents([.hour, .minute], from: time)
        match.second = 0
        return days.filter { (1...7).contains($0) }.compactMap { day in
            match.weekday = day % 7 + 1
            return cal.nextDate(after: now, matching: match, matchingPolicy: .strict)
        }.min()
    }
}

/// Non-secret inputs. The server owns the profile, CI policy and credentials.
public struct GitLabRelease: Codable, Hashable, Sendable {
    public enum Provider: String, Codable, Sendable { case gitlab, github }
    // Older persisted release snapshots have no provider and always use GitLab.
    public var provider: Provider?
    public var profile: String
    public var target: String
    public var previous: String
    public var snapshot: Snapshot?
    public var expectedProject: String?
    public var expectedService: String?
    public var expectedEnvironment: String?

    public init(profile: String = "", target: String = "", previous: String = "", provider: Provider? = nil) {
        self.provider = provider
        self.profile = profile
        self.target = target
        self.previous = previous
    }

    public struct Snapshot: Codable, Hashable, Sendable {
        public let project: String
        public let service: String
        public let environment: String
        public let previous: String
        public let oldDigest: String
        public let newDigest: String
        public let config: String
        public let commit: String
    }
}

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
    public var preflight: String
    /// A file name under ~/.ai-studio/secrets on the server. Never store its contents.
    public var credentialFile: String?
    public var release: GitLabRelease?
    public var timing: ServerTiming?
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
                preflight: String = "", createdAt: Date = .now) {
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
        self.preflight = preflight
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
