import Foundation

/// A replica set managed as the mongo-compass extension's cluster commands manage it: its members with their state, lag
/// and settings; the primary stepped down, a member made primary, frozen, put in maintenance or told whom to sync from;
/// members added, removed and changed through a checked `replSetReconfig`; a member's serverStatus and log; the
/// feature compatibility version and the default write concern.
extension MongoSession {
    public struct ReplicaMember: Sendable, Identifiable, Equatable {
        public var id: Int
        public var host: String
        /// stateStr: PRIMARY, SECONDARY, ARBITER, RECOVERING, STARTUP2, (not reachable/healthy)…
        public var state: String
        public var healthy: Bool
        /// The member the page's connection talks to.
        public var isSelf = false
        public var uptime: Double?
        public var optime: Date?
        /// Seconds behind the primary; nil for the primary, an arbiter or when unknown.
        public var lag: Double?
        public var ping: Double?
        public var syncSource: String?
        public var electionDate: Date?
        public var heartbeatMessage: String?
        public var priority: Double = 1
        public var votes = 1
        public var hidden = false
        public var arbiter = false
        public var delay = 0
        public var buildIndexes = true
        public var tags: [String: String] = [:]

        public var isPrimary: Bool { state == "PRIMARY" }
        public var isSecondary: Bool { state == "SECONDARY" }
        /// Could win an election: votes, priority above 0, not hidden, delayed or an arbiter.
        public var electable: Bool { !arbiter && !hidden && votes > 0 && priority > 0 && delay == 0 }
    }

    public struct ReplicaSet: Sendable, Equatable {
        public var name: String
        public var term: Int?
        public var configVersion: Int
        public var primary: String?
        public var members: [ReplicaMember]
        public var heartbeatMillis: Int?
        public var electionTimeoutMillis: Int?
        /// "8.0" and the like; while an upgrade or downgrade is under way, also the version it goes to.
        public var featureCompatibility: String?
        public var defaultWriteConcern: BSON.Document?
        /// "implicit" when nobody set one, "global" when someone did.
        public var writeConcernSource: String?

        public var healthy: Int { members.filter(\.healthy).count }
    }

    public func replicaSet() async throws -> ReplicaSet {
        let client = try connected()
        let status = try await client.run(["replSetGetStatus": .int32(1)], database: "admin")
        let config = try await client.run(["replSetGetConfig": .int32(1)], database: "admin")["config"]?.document ?? [:]
        var set = Self.replicaSet(status: status, config: config)
        if let fcv = try? await client.run(["getParameter": .int32(1), "featureCompatibilityVersion": .int32(1)], database: "admin")["featureCompatibilityVersion"]?.document {
            set.featureCompatibility = [fcv["version"]?.stringValue, fcv["targetVersion"]?.stringValue.map { "→ " + $0 }].compactMap { $0 }.joined(separator: " ")
        }
        if let concern = try? await client.run(["getDefaultRWConcern": .int32(1)], database: "admin") {
            set.defaultWriteConcern = concern["defaultWriteConcern"]?.document
            set.writeConcernSource = concern["defaultWriteConcernSource"]?.stringValue
        }
        return set
    }

    static func replicaSet(status: BSON.Document, config: BSON.Document) -> ReplicaSet {
        let configured = Dictionary((config["members"]?.array ?? []).compactMap(\.document).map { ($0["_id"]?.int ?? -1, $0) }, uniquingKeysWith: { first, _ in first })
        let reported = (status["members"]?.array ?? []).compactMap(\.document)
        let primaryOptime = reported.first { $0["stateStr"]?.stringValue == "PRIMARY" }.flatMap { date($0["optimeDate"]) }
        let members = reported.map { member -> ReplicaMember in
            let id = member["_id"]?.int ?? -1
            let settings = configured[id] ?? [:]
            let state = member["stateStr"]?.stringValue ?? "?"
            let optime = date(member["optimeDate"])
            var result = ReplicaMember(id: id, host: member["name"]?.stringValue ?? "?", state: state, healthy: member["health"]?.number == 1)
            result.isSelf = member["self"]?.boolValue ?? false
            result.uptime = member["uptime"]?.number
            result.optime = optime
            if ["SECONDARY", "RECOVERING"].contains(state), let primaryOptime, let optime {
                result.lag = max(0, primaryOptime.timeIntervalSince(optime))
            }
            result.ping = member["pingMs"]?.number
            result.syncSource = member["syncSourceHost"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            result.electionDate = date(member["electionDate"])
            result.heartbeatMessage = member["lastHeartbeatMessage"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            result.arbiter = settings["arbiterOnly"]?.boolValue ?? (state == "ARBITER")
            result.priority = settings["priority"]?.number ?? (result.arbiter ? 0 : 1)
            result.votes = settings["votes"]?.int ?? 1
            result.hidden = settings["hidden"]?.boolValue ?? false
            result.delay = (settings["secondaryDelaySecs"] ?? settings["slaveDelay"])?.int ?? 0
            result.buildIndexes = settings["buildIndexes"]?.boolValue ?? true
            for (key, value) in settings["tags"]?.document?.fields ?? [] { result.tags[key] = value.stringValue ?? "" }
            return result
        }
        let settings = config["settings"]?.document
        return ReplicaSet(name: status["set"]?.stringValue ?? config["_id"]?.stringValue ?? "?", term: status["term"]?.int,
                          configVersion: config["version"]?.int ?? 0, primary: members.first(where: \.isPrimary)?.host, members: members,
                          heartbeatMillis: settings?["heartbeatIntervalMillis"]?.int, electionTimeoutMillis: settings?["electionTimeoutMillis"]?.int)
    }

    private static func date(_ value: BSON?) -> Date? {
        if case .date(let milliseconds) = value { return Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
        return nil
    }

    /// The server this session talks to and the set's primary, as hello says.
    func hello() async throws -> (me: String?, writable: Bool, primary: String?) {
        let reply = try await connected().run(["hello": .int32(1)], database: "admin")
        return (reply["me"]?.stringValue, reply["isWritablePrimary"]?.boolValue ?? false, reply["primary"]?.stringValue)
    }
}

/// The connection string pointed at one member with the same sign-in and options, for what has to run on that
/// member: replSetFreeze, replSetMaintenance, replSetSyncFrom, its serverStatus and log.
extension MongoURI {
    public static func member(_ uri: String, host: String) async throws -> String {
        var parsed = try MongoURI(uri)
        if parsed.srv {
            for (name, value) in await MongoDNS.options(for: parsed.hosts[0].host) where parsed.options[name] == nil { parsed.options[name] = value }
            if parsed.options["tls"] == nil && parsed.options["ssl"] == nil { parsed.options["tls"] = "true" }
            parsed.srv = false
        }
        parsed.options["replicaset"] = nil
        parsed.options["directconnection"] = "true"
        let parts = host.split(separator: ":")
        parsed.hosts = [(String(parts[0]), parts.count > 1 ? Int(parts[1]) ?? 27017 : 27017)]
        return parsed.text
    }

    /// Written back as a connection string.
    var text: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        func encoded(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value }
        var text = srv ? "mongodb+srv://" : "mongodb://"
        if !user.isEmpty { text += encoded(user) + (password.isEmpty ? "" : ":" + encoded(password)) + "@" }
        text += hosts.map { $0.host.contains(":") ? "[\($0.host)]:\($0.port)" : "\($0.host):\($0.port)" }.joined(separator: ",")
        text += "/" + encoded(database)
        if !options.isEmpty { text += "?" + options.sorted { $0.key < $1.key }.map { "\($0.key)=\(encoded($0.value))" }.joined(separator: "&") }
        return text
    }
}

/// What changes a replica set: each command on a connection of its own, to the primary or to the member it is about.
public struct MongoReplication: Sendable {
    public let uri: String

    public init(uri: String) {
        self.uri = uri
    }

    /// A session on `host`, or on the primary when nil.
    func session(_ host: String?) async throws -> MongoSession {
        let session = MongoSession()
        do {
            _ = try await session.connect(uri)
            let hello = try await session.hello()
            let wanted = host ?? (hello.writable ? hello.me : hello.primary)
            guard let wanted else { throw MongoError(code: 0, message: String(localized: "The replica set has no primary right now.")) }
            if let me = hello.me, Self.same(me, wanted) { return session }
            _ = try await session.connect(try await MongoURI.member(uri, host: wanted))
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    func on<T: Sendable>(_ host: String?, _ work: (MongoSession) async throws -> T) async throws -> T {
        let session = try await session(host)
        do {
            let result = try await work(session)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    func command(_ command: BSON.Document, on host: String?) async throws -> BSON.Document {
        try await on(host) { try await $0.connectedClient().run(command, database: "admin") }
    }

    public func read() async throws -> MongoSession.ReplicaSet {
        try await on(nil) { try await $0.replicaSet() }
    }

    // MARK: Elections

    /// The primary steps down for `seconds` and waits up to `catchUp` for a secondary to catch up.
    public func stepDown(seconds: Int = 60, catchUp: Int = 10) async throws {
        try await on(nil) { session in
            do {
                _ = try await session.connectedClient().run(["replSetStepDown": .int32(Int32(seconds)), "secondaryCatchUpPeriodSecs": .int32(Int32(catchUp))],
                                                            database: "admin")
            } catch let error as MongoError {
                throw error
            } catch {
                // The primary may close connections as it steps down; that is the step down working.
            }
        }
    }

    /// The member doesn't seek election for `seconds`; 0 lets it again.
    public func freeze(_ host: String, seconds: Int) async throws {
        _ = try await command(["replSetFreeze": .int32(Int32(seconds))], on: host)
    }

    public func maintenance(_ host: String, on: Bool) async throws {
        _ = try await command(["replSetMaintenance": .bool(on)], on: host)
    }

    /// The member copies the oplog from `source` until it restarts or the source fails; what it synced from before.
    public func syncFrom(_ host: String, source: String) async throws -> String? {
        let reply = try await command(["replSetSyncFrom": .string(source)], on: host)
        return reply["prevSyncTarget"]?.stringValue ?? reply["warning"]?.stringValue
    }

    /// Makes `host` the primary as the extension does: the other electable secondaries frozen, the primary stepped
    /// down, the election awaited, the others let go. Where they can't be frozen, by priority: the member's raised
    /// above the rest, then put back once it has won when that can't move the primary away again.
    public func makePrimary(_ host: String, report: @Sendable (String) -> Void = { _ in }) async throws -> String {
        let set = try await read()
        guard let target = set.members.first(where: { Self.same($0.host, host) }) else {
            throw MongoError(code: 0, message: String(localized: "\(host) is not a member of \(set.name)."))
        }
        if target.isPrimary { return String(localized: "\(host) already is the primary.") }
        guard target.isSecondary, target.healthy else {
            throw MongoError(code: 0, message: String(localized: "\(host) is \(target.state); only a healthy secondary can become the primary."))
        }
        guard target.electable else {
            throw MongoError(code: 0, message: String(localized: "\(host) can't become the primary: it has priority 0, is hidden, delayed, doesn't vote or is an arbiter."))
        }
        // A member stepped down in the last minute, or frozen, doesn't stand; replSetFreeze 0 lets it again.
        try? await freeze(host, seconds: 0)
        let others = set.members.filter { !Self.same($0.host, host) && $0.isSecondary && $0.priority > 0 && !$0.arbiter }
        var frozen: [String] = []
        do {
            report(String(localized: "Freezing the other secondaries…"))
            for member in others {
                try await freeze(member.host, seconds: 120)
                frozen.append(member.host)
            }
        } catch {
            for member in frozen { try? await freeze(member, seconds: 0) }
            return try await makePrimaryByPriority(target, in: set, report: report)
        }
        do {
            report(String(localized: "Stepping down \(set.primary ?? "the primary")…"))
            try await stepDown(seconds: 60, catchUp: 30)
            report(String(localized: "Waiting for \(host) to win the election…"))
            try await waitForPrimary(host, seconds: 90)
        } catch {
            for member in frozen { try? await freeze(member, seconds: 0) }
            throw error
        }
        for member in frozen { try? await freeze(member, seconds: 0) }
        return String(localized: "\(host) is now the primary of \(set.name).")
    }

    private func makePrimaryByPriority(_ target: MongoSession.ReplicaMember, in set: MongoSession.ReplicaSet,
                                       report: @Sendable (String) -> Void) async throws -> String {
        let highest = set.members.filter { !Self.same($0.host, target.host) }.map(\.priority).max() ?? 1
        let raised = min(1000, highest + 1)
        report(String(localized: "Raising the priority of \(target.host) to \(Self.number(raised))…"))
        let plan = try await plan { try Self.update(target.host, MemberChanges(priority: raised), in: &$0) }
        guard plan.errors.isEmpty else { throw MongoError(code: 0, message: plan.errors.joined(separator: " ")) }
        try await apply(plan)
        report(String(localized: "Waiting for \(target.host) to take over…"))
        try await waitForPrimary(target.host, seconds: 120)
        guard target.priority >= highest else {
            return String(localized: "\(target.host) is now the primary of \(set.name). Its priority stays at \(Self.number(raised)) so the previous primary doesn't take over again.")
        }
        let back = try await self.plan { try Self.update(target.host, MemberChanges(priority: target.priority), in: &$0) }
        try await apply(back)
        return String(localized: "\(target.host) is now the primary of \(set.name); its priority is back to \(Self.number(target.priority)).")
    }

    /// Waits until `host` (any member when nil) is the primary.
    @discardableResult
    public func waitForPrimary(_ host: String?, seconds: Double) async throws -> String {
        let deadline = Date().addingTimeInterval(seconds)
        var last = ""
        while Date() < deadline {
            do {
                let set = try await on(host) { try await $0.replicaSet() }
                if let primary = set.primary, host.map({ Self.same(primary, $0) }) ?? true { return primary }
            } catch {
                last = error.localizedDescription
            }
            try await Task.sleep(for: .seconds(1))
        }
        let what = host ?? String(localized: "a primary")
        throw MongoError(code: 0, message: String(localized: "Timed out waiting for \(what).") + (last.isEmpty ? "" : " " + last))
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    // MARK: Configuration

    /// A new configuration, checked before `replSetReconfig` as the server would check it and for what is legal
    /// but fragile.
    public struct ReconfigPlan: Sendable {
        public var current: BSON.Document
        public var next: BSON.Document
        public var errors: [String]
        public var warnings: [String]
    }

    public struct NewMember: Sendable {
        public enum Kind: String, Sendable, CaseIterable { case member, hidden, arbiter }
        public var host: String
        public var kind: Kind = .member
        public var priority: Double = 1
        public var votes = 1
        public var delay = 0
        public var buildIndexes = true
        public var tags: [String: String] = [:]

        public init(host: String, kind: Kind = .member) {
            self.host = host
            self.kind = kind
        }
    }

    public struct MemberChanges: Sendable {
        public var priority: Double?
        public var votes: Int?
        public var hidden: Bool?
        public var delay: Int?
        public var tags: [String: String]?

        public init(priority: Double? = nil, votes: Int? = nil, hidden: Bool? = nil, delay: Int? = nil, tags: [String: String]? = nil) {
            self.priority = priority
            self.votes = votes
            self.hidden = hidden
            self.delay = delay
            self.tags = tags
        }
    }

    public func currentConfig() async throws -> BSON.Document {
        try await command(["replSetGetConfig": .int32(1)], on: nil)["config"]?.document ?? [:]
    }

    /// The configuration `change` makes of the current one, its version raised, checked against the members' health.
    public func plan(_ change: @Sendable (inout BSON.Document) throws -> Void) async throws -> ReconfigPlan {
        try await on(nil) { session in
            let client = try await session.connectedClient()
            let status = try await client.run(["replSetGetStatus": .int32(1)], database: "admin")
            let current = try await client.run(["replSetGetConfig": .int32(1)], database: "admin")["config"]?.document ?? [:]
            var next = current
            try change(&next)
            next["version"] = .int32(Int32((current["version"]?.int ?? 0) + 1))
            let members = MongoSession.replicaSet(status: status, config: current).members
            return Self.check(current: current, next: next, members: members)
        }
    }

    static func check(current: BSON.Document, next: BSON.Document, members: [MongoSession.ReplicaMember]) -> ReconfigPlan {
        var (errors, warnings) = validate(next)
        let (majorityErrors, majorityWarnings) = majorityAfter(next, members: members)
        errors += majorityErrors
        warnings += majorityWarnings
        if votingChanges(current, next) > 1 {
            errors.append(String(localized: "Add, remove or change the vote of one voting member at a time."))
        }
        return ReconfigPlan(current: current, next: next, errors: errors, warnings: warnings)
    }

    /// Applies a plan on the primary (`force` on the member the page talks to, for a set that has lost its majority).
    public func apply(_ plan: ReconfigPlan, force: Bool = false) async throws {
        var command: BSON.Document = ["replSetReconfig": .document(plan.next), "maxTimeMS": .int32(60_000)]
        if force { command["force"] = .bool(true) }
        if force {
            // Forced on the member the page talks to: the set may have no primary to take it.
            let session = MongoSession()
            do {
                _ = try await session.connect(uri)
                _ = try await session.connectedClient().run(command, database: "admin")
                await session.close()
            } catch {
                await session.close()
                throw error
            }
        } else {
            _ = try await self.command(command, on: nil)
        }
    }

    /// The configuration from mongosh text, as the page's editor holds it.
    public func plan(text: String) async throws -> ReconfigPlan {
        guard case .document(let edited) = try MongoShell.document(text) else {
            throw MongoError(code: 0, message: String(localized: "The configuration is a document: { _id: …, members: [ … ] }."))
        }
        return try await plan { config in
            let version = config["version"]
            config = edited
            config["version"] = version
        }
    }

    static func members(_ config: BSON.Document) -> [BSON.Document] {
        (config["members"]?.array ?? []).compactMap(\.document)
    }

    static func add(_ member: NewMember, to config: inout BSON.Document) throws {
        var members = members(config)
        if members.contains(where: { same($0["host"]?.stringValue ?? "", member.host) }) {
            throw MongoError(code: 0, message: String(localized: "\(member.host) already is a member."))
        }
        let id = (members.compactMap { $0["_id"]?.int }.max() ?? -1) + 1
        var entry: BSON.Document = ["_id": .int32(Int32(id)), "host": .string(member.host)]
        switch member.kind {
        case .arbiter:
            entry["arbiterOnly"] = .bool(true)
            entry["priority"] = .int32(0)
        case .member, .hidden:
            let zero = member.kind == .hidden || member.delay > 0 || member.votes == 0 || !member.buildIndexes
            entry["priority"] = zero ? .int32(0) : .double(member.priority)
            entry["votes"] = .int32(Int32(member.votes))
            if member.kind == .hidden { entry["hidden"] = .bool(true) }
            if member.delay > 0 { entry["secondaryDelaySecs"] = .int32(Int32(member.delay)) }
            if !member.buildIndexes { entry["buildIndexes"] = .bool(false) }
        }
        if !member.tags.isEmpty {
            entry["tags"] = .document(BSON.Document(member.tags.sorted { $0.key < $1.key }.map { ($0.key, BSON.string($0.value)) }))
        }
        members.append(entry)
        config["members"] = .array(members.map(BSON.document))
    }

    static func remove(_ host: String, from config: inout BSON.Document) throws {
        let members = members(config)
        let rest = members.filter { !same($0["host"]?.stringValue ?? "", host) }
        if rest.count == members.count { throw MongoError(code: 0, message: String(localized: "\(host) is not a member.")) }
        config["members"] = .array(rest.map(BSON.document))
    }

    static func update(_ host: String, _ changes: MemberChanges, in config: inout BSON.Document) throws {
        var members = members(config)
        guard let index = members.firstIndex(where: { same($0["host"]?.stringValue ?? "", host) }) else {
            throw MongoError(code: 0, message: String(localized: "\(host) is not a member."))
        }
        var member = members[index]
        if let priority = changes.priority { member["priority"] = .double(priority) }
        if let votes = changes.votes {
            member["votes"] = .int32(Int32(votes))
            if votes == 0 { member["priority"] = .int32(0) }
        }
        if let hidden = changes.hidden {
            member["hidden"] = .bool(hidden)
            if hidden { member["priority"] = .int32(0) }
        }
        if let delay = changes.delay {
            member["secondaryDelaySecs"] = .int32(Int32(delay))
            member["slaveDelay"] = nil
            if delay > 0 { member["priority"] = .int32(0) }
        }
        if let tags = changes.tags {
            member["tags"] = .document(BSON.Document(tags.sorted { $0.key < $1.key }.map { ($0.key, BSON.string($0.value)) }))
        }
        members[index] = member
        config["members"] = .array(members.map(BSON.document))
    }

    public static func adding(_ member: NewMember) -> @Sendable (inout BSON.Document) throws -> Void { { try add(member, to: &$0) } }
    public static func removing(_ host: String) -> @Sendable (inout BSON.Document) throws -> Void { { try remove(host, from: &$0) } }
    public static func updating(_ host: String, _ changes: MemberChanges) -> @Sendable (inout BSON.Document) throws -> Void { { try update(host, changes, in: &$0) } }

    private static func votes(_ member: BSON.Document) -> Int { member["votes"]?.int ?? 1 }
    private static func priority(_ member: BSON.Document) -> Double {
        member["priority"]?.number ?? ((member["arbiterOnly"]?.boolValue ?? false) ? 0 : 1)
    }
    private static func delay(_ member: BSON.Document) -> Int { (member["secondaryDelaySecs"] ?? member["slaveDelay"])?.int ?? 0 }

    /// The rules the server enforces on a configuration, said readably, and what is legal but fragile.
    static func validate(_ config: BSON.Document) -> (errors: [String], warnings: [String]) {
        var errors: [String] = []
        var warnings: [String] = []
        let members = members(config)
        if members.isEmpty { errors.append(String(localized: "A replica set needs at least one member.")) }
        if members.count > 50 { errors.append(String(localized: "A replica set has at most 50 members; this one would have \(members.count).")) }
        var ids = Set<Int>()
        var hosts = Set<String>()
        for member in members {
            let host = member["host"]?.stringValue ?? "?"
            let id = member["_id"]?.int ?? -1
            if !ids.insert(id).inserted { errors.append(String(localized: "Two members have _id \(id).")) }
            if !hosts.insert(host.lowercased()).inserted { errors.append(String(localized: "\(host) is listed twice.")) }
            let votes = votes(member)
            let priority = priority(member)
            let arbiter = member["arbiterOnly"]?.boolValue ?? false
            let hidden = member["hidden"]?.boolValue ?? false
            if votes != 0 && votes != 1 { errors.append(String(localized: "\(host): votes are 0 or 1.")) }
            if priority < 0 || priority > 1000 { errors.append(String(localized: "\(host): priority is from 0 to 1000.")) }
            if arbiter && priority != 0 { errors.append(String(localized: "\(host): an arbiter has priority 0.")) }
            if hidden && priority != 0 { errors.append(String(localized: "\(host): a hidden member has priority 0.")) }
            if delay(member) > 0 && priority != 0 { errors.append(String(localized: "\(host): a delayed member has priority 0.")) }
            if delay(member) > 0 && !hidden { warnings.append(String(localized: "\(host) is delayed but not hidden: clients may read old data from it.")) }
            if votes == 0 && priority != 0 { errors.append(String(localized: "\(host): a member without a vote has priority 0.")) }
            if member["buildIndexes"]?.boolValue == false && priority != 0 { errors.append(String(localized: "\(host): a member without indexes has priority 0.")) }
        }
        let voting = members.filter { votes($0) == 1 }
        if voting.count > 7 { errors.append(String(localized: "At most 7 members vote; \(voting.count) would.")) }
        let electable = members.filter { votes($0) == 1 && priority($0) > 0 && !($0["arbiterOnly"]?.boolValue ?? false) }
        if !members.isEmpty && electable.isEmpty {
            errors.append(String(localized: "No member could become the primary: each is an arbiter, hidden, delayed, without a vote or of priority 0."))
        }
        if !voting.isEmpty && voting.count % 2 == 0 {
            warnings.append(String(localized: "\(voting.count) voting members survive no more failures than \(voting.count - 1): add a voting member or an arbiter, or take one member's vote."))
        }
        let arbiters = members.filter { $0["arbiterOnly"]?.boolValue ?? false }
        if arbiters.count > 1 { warnings.append(String(localized: "More than one arbiter isn't recommended.")) }
        if !arbiters.isEmpty { warnings.append(String(localized: "With an arbiter, majority writes stall while a member with data is down.")) }
        return (errors, warnings)
    }

    /// Whether the voting members that are healthy now would still be a majority of the new configuration.
    static func majorityAfter(_ next: BSON.Document, members status: [MongoSession.ReplicaMember]) -> (errors: [String], warnings: [String]) {
        let healthy = Set(status.filter(\.healthy).map { $0.host.lowercased() })
        let voting = members(next).filter { votes($0) == 1 }
        let healthyVoting = voting.filter { healthy.contains(($0["host"]?.stringValue ?? "").lowercased()) }.count
        let majority = voting.count / 2 + 1
        if healthyVoting < majority {
            return ([String(localized: "Only \(healthyVoting) of \(voting.count) voting members would be healthy; electing a primary takes \(majority).")], [])
        }
        if healthyVoting == majority && voting.count > 1 {
            return ([], [String(localized: "After this the set can't lose another voting member without losing its primary.")])
        }
        return ([], [])
    }

    /// Votes gained or lost between two configurations; the server takes one at a time.
    static func votingChanges(_ current: BSON.Document, _ next: BSON.Document) -> Int {
        let before = Dictionary(members(current).map { ($0["_id"]?.int ?? -1, votes($0)) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(members(next).map { ($0["_id"]?.int ?? -1, votes($0)) }, uniquingKeysWith: { first, _ in first })
        var changes = after.filter { before[$0.key, default: 0] != $0.value }.count
        changes += before.filter { after[$0.key] == nil && $0.value == 1 }.count
        return changes
    }

    // MARK: A member's own

    /// serverStatus of one member, as the Server page's numbers.
    public func status(_ host: String) async throws -> [DatabaseOverview.Metric] {
        let status = try await command(["serverStatus": .int32(1), "repl": .int32(1), "metrics": .int32(0), "locks": .int32(0)], on: host)
        return MongoSession.metrics(status)
    }

    public struct LogLine: Sendable, Identifiable, Equatable {
        public var id: Int
        public var time: Date?
        /// F, E, W, I, D1…D5.
        public var severity: String
        public var component: String
        public var message: String
        /// The attributes as mongosh text, or the whole line when it isn't JSON.
        public var details: String
    }

    /// The member's recent log (getLog global), oldest first.
    public func log(_ host: String) async throws -> [LogLine] {
        let reply = try await command(["getLog": .string("global")], on: host)
        return (reply["log"]?.array ?? []).compactMap(\.stringValue).enumerated().map { Self.logLine($1, id: $0) }
    }

    static func logLine(_ text: String, id: Int) -> LogLine {
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LogLine(id: id, severity: "", component: "", message: text, details: "")
        }
        var time: Date?
        if let stamp = (object["t"] as? [String: Any])?["$date"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            time = formatter.date(from: stamp)
        }
        var message = object["msg"] as? String ?? text
        var details = ""
        // WiredTiger's own words sit inside attr.message.msg under a "WiredTiger message" heading.
        if let inner = ((object["attr"] as? [String: Any])?["message"] as? [String: Any])?["msg"] as? String {
            return LogLine(id: id, time: time, severity: object["s"] as? String ?? "", component: object["c"] as? String ?? "", message: inner, details: "")
        }
        if let attributes = object["attr"], JSONSerialization.isValidJSONObject(attributes),
           let json = try? JSONSerialization.data(withJSONObject: attributes, options: [.sortedKeys, .withoutEscapingSlashes]) {
            details = String(decoding: json, as: UTF8.self)
        }
        message = message.isEmpty ? text : message
        return LogLine(id: id, time: time, severity: object["s"] as? String ?? "", component: object["c"] as? String ?? "",
                       message: message, details: details)
    }

    // MARK: Settings

    /// setFeatureCompatibilityVersion on the primary; MongoDB 7 and later want `confirm`.
    public func setFeatureCompatibility(_ version: String, serverVersion: String?) async throws {
        var command: BSON.Document = ["setFeatureCompatibilityVersion": .string(version)]
        if (serverVersion.flatMap { Int($0.prefix { $0 != "." }) } ?? 0) >= 7 { command["confirm"] = .bool(true) }
        _ = try await self.command(command, on: nil)
    }

    /// The versions a server can be set to: its own and the one before.
    public static func featureCompatibilityChoices(serverVersion: String?) -> [String] {
        let parts = (serverVersion ?? "").split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return [] }
        let own = "\(parts[0]).\(parts[1])"
        let previous: String = switch (parts[0], parts[1]) {
        case (8, 0): "7.0"
        case (7, 0): "6.0"
        case (6, 0): "5.0"
        case (5, 0): "4.4"
        case (let major, let minor) where minor > 0: "\(major).\(minor - 1)"
        case (let major, _): "\(major - 1).0"
        }
        return [own, previous]
    }

    /// The write concern a write gets when it names none: w (a number or "majority"), j, wtimeout.
    public func setDefaultWriteConcern(w: String, journal: Bool?, timeoutMS: Int?) async throws {
        var concern: BSON.Document = ["w": Int32(w).map(BSON.int32) ?? .string(w)]
        if let journal { concern["j"] = .bool(journal) }
        if let timeoutMS, timeoutMS > 0 { concern["wtimeout"] = .int32(Int32(timeoutMS)) }
        _ = try await command(["setDefaultRWConcern": .int32(1), "defaultWriteConcern": .document(concern)], on: nil)
    }
}
