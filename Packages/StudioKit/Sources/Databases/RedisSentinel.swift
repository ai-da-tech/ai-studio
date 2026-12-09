import Foundation

/// What a Redis Sentinel watches: each master it was told to monitor, the replicas it found behind it and the other
/// sentinels voting with it on a failover.
public struct RedisSentinelState: Sendable, Equatable {
    public struct Master: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let address: String
        public let flags: [String]
        public let quorum: Int
        public let replicas: [Node]
        public let sentinels: [Node]
        public let failoverState: String

        /// Down by this sentinel's own look (s_down) or by the quorum's (o_down).
        public var isDown: Bool { flags.contains { $0 == "s_down" || $0 == "o_down" || $0 == "disconnected" } }
        public var isFailingOver: Bool { flags.contains { $0.hasPrefix("failover") } || (!failoverState.isEmpty && failoverState != "none") }
        /// Sentinels that would vote: this one and the others it sees.
        public var voters: Int { 1 + sentinels.filter { !$0.isDown }.count }
    }

    public struct Node: Sendable, Equatable, Identifiable {
        public var id: String { address }
        public let address: String
        public let flags: [String]
        /// Replicas: how their link to the master is ("ok", "err"), and how far behind they report themselves.
        public let linkStatus: String
        public let offset: Int?
        /// Milliseconds since the node last answered a PING.
        public let lastPing: Int?

        public var isDown: Bool { flags.contains { $0 == "s_down" || $0 == "o_down" || $0 == "disconnected" } }
    }

    public let masters: [Master]
}

extension RedisSession {
    /// A sentinel's masters, each with its replicas and the other sentinels.
    public func sentinel() async throws -> RedisSentinelState {
        let masters = try Self.maps(try await call(["SENTINEL", "MASTERS"]))
        var found: [RedisSentinelState.Master] = []
        for master in masters {
            let name = master["name"] ?? ""
            let more = try await pipeline([["SENTINEL", "REPLICAS", name], ["SENTINEL", "SENTINELS", name]])
            found.append(RedisSentinelState.Master(
                name: name,
                address: Self.address(master),
                flags: Self.flags(master),
                quorum: Int(master["quorum"] ?? "") ?? 0,
                replicas: (try? Self.maps(Self.checked(more[0])))?.map(Self.node) ?? [],
                sentinels: (try? Self.maps(Self.checked(more[1])))?.map(Self.node) ?? [],
                failoverState: master["failover-state"] ?? ""))
        }
        return RedisSentinelState(masters: found.sorted { $0.name < $1.name })
    }

    /// Promotes one of the master's replicas without asking the other sentinels, as SENTINEL FAILOVER does.
    public func sentinelFailover(_ master: String) async throws {
        try await call(["SENTINEL", "FAILOVER", master])
    }

    /// Replies as lists of alternating field names and values, each made a dictionary; RESP3's maps arrive flat too.
    static func maps(_ reply: RedisReply) throws -> [[String: String]] {
        (reply.elements ?? []).map { entry in
            let flat = (entry.elements ?? []).map { $0.string ?? $0.integer.map(String.init) ?? "" }
            var map: [String: String] = [:]
            for pair in pairs(flat) where pair.count == 2 { map[pair[0]] = pair[1] }
            return map
        }
    }

    static func address(_ map: [String: String]) -> String {
        "\(map["ip"] ?? "?"):\(map["port"] ?? "?")"
    }

    static func flags(_ map: [String: String]) -> [String] {
        // Sentinel still says "slave"; shown as Redis says it elsewhere now.
        (map["flags"] ?? "").split(separator: ",").map { $0 == "slave" ? "replica" : String($0) }
    }

    static func node(_ map: [String: String]) -> RedisSentinelState.Node {
        RedisSentinelState.Node(
            address: address(map),
            flags: flags(map),
            linkStatus: map["master-link-status"] ?? "",
            offset: map["slave-repl-offset"].flatMap { Int($0) },
            lastPing: map["last-ok-ping-reply"].flatMap { Int($0) })
    }
}
