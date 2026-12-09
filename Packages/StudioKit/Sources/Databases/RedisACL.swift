import Foundation

/// A Redis's users as its ACL keeps them (Redis 6 and later): who may sign in, with which commands, keys and channels.
public struct RedisACL: Sendable, Equatable {
    public struct User: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let enabled: Bool
        /// Anyone may sign in as it, with any password or none.
        public let noPassword: Bool
        /// How many passwords it has; their hashes aren't shown.
        public let passwords: Int
        /// Rules as ACL GETUSER gives them: "+@all -flushall", "~* %R~cache:*", "&*".
        public let commands: String
        public let keys: String
        public let channels: String
        /// Redis 7's further sets of rules, each in parentheses as ACL SETUSER takes them.
        public let selectors: [String]

        public init(name: String, enabled: Bool, noPassword: Bool, passwords: Int, commands: String, keys: String, channels: String, selectors: [String] = []) {
            self.name = name
            self.enabled = enabled
            self.noPassword = noPassword
            self.passwords = passwords
            self.commands = commands
            self.keys = keys
            self.channels = channels
            self.selectors = selectors
        }

        /// Its rules in a word: what the page shows in the table.
        public var reach: Reach {
            let rules = commands.split(separator: " ").map(String.init)
            if rules.isEmpty || rules == ["-@all"] { return .nothing }
            if rules.first == "+@all" { return rules.count == 1 ? .everything : .mostly }
            if rules.allSatisfy({ $0.hasPrefix("+@read") || $0.hasPrefix("+@connection") || $0.hasPrefix("-") || $0 == "+@keyspace" && false }) && rules.contains("+@read") {
                return .reading
            }
            return .some
        }

        public enum Reach: Sendable { case nothing, reading, some, mostly, everything }
    }

    /// A command ACL LOG kept as refused: who, what and why.
    public struct Denial: Sendable, Equatable, Identifiable {
        public let id: String
        public let count: Int
        /// "command", "key", "channel" or "auth".
        public let reason: String
        public let context: String
        public let object: String
        public let user: String
        public let age: Double
        public let client: String
    }

    public let users: [User]
    public let signedIn: String
    /// The command categories ACL CAT lists, for writing rules.
    public let categories: [String]
    /// Where ACL SAVE writes; empty when the users live in redis.conf or in memory only.
    public let aclFile: String
    public let denials: [Denial]

    public func user(_ name: String) -> User? { users.first { $0.name == name } }
}

/// The ACL SETUSER and DELUSER commands the page sends, as arguments.
public enum RedisACLCommands {
    /// What a new user may do to begin with.
    public enum Template: String, CaseIterable, Sendable {
        case readOnly, readWrite, everything, nothing

        public var rules: [String] {
            switch self {
            case .readOnly: ["+@read", "+@connection", "~*", "&*"]
            case .readWrite: ["+@all", "-@dangerous", "-@admin", "~*", "&*"]
            case .everything: ["+@all", "~*", "&*"]
            case .nothing: []
            }
        }
    }

    /// A user that is on, with the password given (none when empty: then anyone may sign in as it) and the template's rules.
    public static func create(_ name: String, password: String, template: Template) -> [String] {
        ["ACL", "SETUSER", name, "reset", "on", password.isEmpty ? "nopass" : ">" + password] + template.rules
    }

    public static func enable(_ name: String, _ on: Bool) -> [String] {
        ["ACL", "SETUSER", name, on ? "on" : "off"]
    }

    /// The password in place of all it had.
    public static func password(_ name: String, _ password: String) -> [String] {
        ["ACL", "SETUSER", name, "resetpass", ">" + password]
    }

    public static func noPassword(_ name: String) -> [String] {
        ["ACL", "SETUSER", name, "nopass"]
    }

    /// Commands, key and channel patterns in place of the ones it had; its selectors stay.
    public static func rules(_ name: String, commands: String, keys: String, channels: String) -> [String] {
        ["ACL", "SETUSER", name, "nocommands", "resetkeys", "resetchannels"] + words(commands) + words(keys) + words(channels)
    }

    public static func delete(_ name: String) -> [String] {
        ["ACL", "DELUSER", name]
    }

    /// Rules as typed: words split at spaces. A key pattern "~*" or "%R~cache:*" without its sign gets "~", a channel "&".
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

extension RedisSession {
    /// The users with their rules, who is signed in, the categories and the refusals ACL LOG keeps.
    public func acl() async throws -> RedisACL {
        let names = (try await call(["ACL", "USERS"]).elements ?? []).compactMap(\.string)
        let details = names.isEmpty ? [] : try await pipeline(names.map { ["ACL", "GETUSER", $0] })
        let users = zip(names, details).map { name, reply in Self.aclUser(name, reply) }
        let rest = try await pipeline([["ACL", "WHOAMI"], ["ACL", "CAT"], ["CONFIG", "GET", "aclfile"], ["ACL", "LOG", "50"]])
        let config = rest[2].elements?.compactMap(\.string) ?? []
        return RedisACL(
            users: users.sorted { $0.name < $1.name },
            signedIn: rest[0].string ?? "",
            categories: (rest[1].elements ?? []).compactMap(\.string).sorted(),
            aclFile: config.count == 2 ? config[1] : "",
            denials: (rest[3].elements ?? []).enumerated().map { index, entry in Self.denial(index, entry) })
    }

    /// Sends an ACL command where the users live: every node of a cluster, as each keeps its own; this server otherwise.
    public func aclChange(_ arguments: [String]) async throws {
        guard isCluster else {
            try await call(arguments)
            return
        }
        for node in try await clusterNodes() { try await node.call(arguments) }
    }

    /// Writes the users to the ACL file, or to redis.conf when there is none.
    public func aclSave(toFile: Bool) async throws {
        let command = toFile ? ["ACL", "SAVE"] : ["CONFIG", "REWRITE"]
        guard isCluster else {
            try await call(command)
            return
        }
        for node in try await clusterNodes() { try await node.call(command) }
    }

    public func aclLogReset() async throws {
        try await call(["ACL", "LOG", "RESET"])
    }

    static func aclUser(_ name: String, _ reply: RedisReply) -> RedisACL.User {
        var fields: [String: RedisReply] = [:]
        let flat = reply.elements ?? []
        for index in stride(from: 0, to: flat.count - 1, by: 2) {
            if let key = flat[index].string { fields[key] = flat[index + 1] }
        }
        func text(_ key: String) -> String {
            // Redis 6 gives keys and channels as lists, 7 as one string.
            if let items = fields[key]?.elements { return items.compactMap(\.string).joined(separator: " ") }
            return fields[key]?.string ?? ""
        }
        let flags = (fields["flags"]?.elements ?? []).compactMap(\.string)
        var keys = text("keys")
        var channels = text("channels")
        // Redis 6 lists bare patterns; 7 writes them with their sign.
        if !keys.isEmpty, !keys.contains("~") { keys = keys.split(separator: " ").map { "~" + $0 }.joined(separator: " ") }
        if !channels.isEmpty, !channels.contains("&") { channels = channels.split(separator: " ").map { "&" + $0 }.joined(separator: " ") }
        if flags.contains("allkeys") { keys = "~*" }
        if flags.contains("allchannels") { channels = "&*" }
        let selectors = (fields["selectors"]?.elements ?? []).map { selector -> String in
            var parts: [String: String] = [:]
            let flat = selector.elements ?? []
            for index in stride(from: 0, to: flat.count - 1, by: 2) {
                if let key = flat[index].string { parts[key] = flat[index + 1].string ?? "" }
            }
            return "(" + [parts["commands"], parts["keys"], parts["channels"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") + ")"
        }
        return RedisACL.User(
            name: name,
            enabled: flags.contains("on"),
            noPassword: flags.contains("nopass"),
            passwords: fields["passwords"]?.elements?.count ?? 0,
            commands: text("commands"),
            keys: keys,
            channels: channels,
            selectors: selectors)
    }

    static func denial(_ index: Int, _ entry: RedisReply) -> RedisACL.Denial {
        var fields: [String: String] = [:]
        let flat = entry.elements ?? []
        for at in stride(from: 0, to: flat.count - 1, by: 2) {
            if let key = flat[at].string { fields[key] = flat[at + 1].string ?? flat[at + 1].integer.map(String.init) ?? "" }
        }
        let client = (fields["client-info"] ?? "").split(separator: " ").first { $0.hasPrefix("addr=") }.map { String($0.dropFirst(5)) } ?? ""
        return RedisACL.Denial(
            id: fields["entry-id"] ?? String(index),
            count: Int(fields["count"] ?? "") ?? 1,
            reason: fields["reason"] ?? "",
            context: fields["context"] ?? "",
            object: fields["object"] ?? "",
            user: fields["username"] ?? "",
            age: Double(fields["age-seconds"] ?? "") ?? 0,
            client: client)
    }
}
