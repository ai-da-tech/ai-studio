import Foundation

/// A database server as its Server page shows it, whatever the engine: a few numbers (connections, memory, load),
/// the cluster's parts as a tree (shards, replica set members, nodes), the operations running now with the
/// longest first, and tables of whatever else the engine tells (replication, slow log, sizes).
public struct DatabaseOverview: Sendable {
    /// "MongoDB 8.0.4 · sharded", "PostgreSQL 17.2".
    public var title: String
    public var metrics: [Metric] = []
    public var nodes: [Node] = []
    public var operations: Operations?
    public var tables: [Table] = []

    /// "1 shard", "3 shards": a node's count under its name.
    public static func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
    /// What couldn't be read, in a line each (no right to a view, a command the server doesn't have).
    public var notes: [String] = []
    /// When it was read, for rates between two reads.
    public var readAt = Date.now

    public init(title: String) {
        self.title = title
    }

    public struct Metric: Sendable, Identifiable, Equatable {
        public enum Tone: Sendable { case normal, good, warning, bad }
        /// A stable key, for the rate between two reads.
        public let id: String
        public let title: String
        public let value: String
        public var detail: String?
        public var tone: Tone = .normal
        /// The counter behind a rate: the page shows the change per second between two reads.
        public var counter: Double?
        /// How full something is, 0…1, drawn as a bar (memory of its limit, connections of the maximum).
        public var fill: Double?
        /// The value as a number, for its chart over time (bytes for memory, a count for connections).
        public var amount: Double?

        /// Metrics chart together by the part of their id before the dot: "op.query" and "op.insert" on one chart
        /// of operations per second, "mem.resident" and "mem.cache" on one of memory, "net.in" and "net.out".
        public var group: String { id.split(separator: ".").first.map(String.init) ?? id }

        public init(_ id: String, _ title: String, _ value: String, detail: String? = nil, tone: Tone = .normal, counter: Double? = nil, fill: Double? = nil,
                    amount: Double? = nil) {
            self.id = id
            self.title = title
            self.value = value
            self.detail = detail
            self.tone = tone
            self.counter = counter
            self.fill = fill
            self.amount = amount
        }
    }

    /// A part of the cluster: a shard, a replica set, a member, a router, a node.
    public struct Node: Sendable, Identifiable {
        public enum Health: Sendable { case good, warning, bad, unknown }
        public let id: String
        /// "rs0", "host:27017".
        public let name: String
        /// "shard", "PRIMARY", "mongos", "replica".
        public let role: String
        public var health: Health
        /// Short facts: "lag 0 s", "uptime 3 d", "v8.0.4".
        public var details: [String]
        public var children: [Node]

        public init(id: String, name: String, role: String, health: Health = .unknown, details: [String] = [], children: [Node] = []) {
            self.id = id
            self.name = name
            self.role = role
            self.health = health
            self.details = details
            self.children = children
        }
    }

    /// What runs now. `id` of each row is what stopping it takes (opid, pid, session id); nil when it can't be stopped.
    public struct Operations: Sendable {
        public var columns: [String]
        public var rows: [Operation]
        /// Rows running at least this long are marked.
        public var longSeconds: Double = 5

        public init(columns: [String], rows: [Operation]) {
            self.columns = columns
            self.rows = rows
        }
    }

    public struct Operation: Sendable, Identifiable {
        public let id: String
        public let seconds: Double?
        public let cells: [String]
        /// The statement or command in full, for its tooltip and copy.
        public let text: String
        public let stoppable: Bool

        public init(id: String, seconds: Double?, cells: [String], text: String, stoppable: Bool = true) {
            self.id = id
            self.seconds = seconds
            self.cells = cells
            self.text = text
            self.stoppable = stoppable
        }
    }

    public struct Table: Sendable, Identifiable {
        public var id: String { title }
        public let title: String
        public let columns: [String]
        public let rows: [[String]]

        public init(title: String, columns: [String], rows: [[String]]) {
            self.title = title
            self.columns = columns
            self.rows = rows
        }
    }
}

/// Numbers as the Server pages write them.
public enum OverviewFormat {
    public static func bytes(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        if value < 1 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .memory)
    }

    public static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? "\(Int(seconds)) s"
    }

    public static func count(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return Int(value).formatted()
    }

    public static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return value.formatted(.percent.precision(.fractionLength(0...1)))
    }
}
