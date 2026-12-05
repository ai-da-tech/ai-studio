import Foundation

/// A Docker Sandbox's network through sbx's policy: the rules that let it reach hosts or not, the requests it
/// made and what became of them, and the requests waiting for the user's answer.
public enum SandboxNetwork {
    public enum Decision: String, Sendable, Codable {
        case allow, deny
    }

    /// A network rule: for every sandbox (sbx's defaults and the user's global ones) or for one.
    public struct Rule: Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let decision: Decision
        public let resources: [String]
        /// Whether it applies to this sandbox only.
        public let isSandboxOwn: Bool
        public let isEditable: Bool
        /// "default", "added", "approval".
        public let createdVia: String
    }

    /// Requests to one host, allowed or blocked, as sbx's proxy counted them.
    public struct Request: Identifiable, Sendable, Equatable {
        public var id: String { "\(isAllowed ? "allowed" : "blocked") \(host)" }
        public let host: String
        public let isAllowed: Bool
        public let count: Int
        public let firstSeen: Date?
        public let lastSeen: Date?
        /// Why it was blocked, as sbx says.
        public let reason: String?

        public init(host: String, isAllowed: Bool, count: Int, firstSeen: Date?, lastSeen: Date?, reason: String?) {
            self.host = host
            self.isAllowed = isAllowed
            self.count = count
            self.firstSeen = firstSeen
            self.lastSeen = lastSeen
            self.reason = reason
        }
    }

    /// A blocked request waiting for an answer; an `allow` option adds a rule for the sandbox.
    public struct Approval: Identifiable, Sendable, Equatable {
        public let id: String
        public let host: String
        public let detail: String
        public let createdAt: Date?
        public let options: [Option]

        public struct Option: Sendable, Equatable {
            public let id: String
            public let label: String
        }
    }

    // MARK: Reading

    public static func rules(of sandbox: String) async throws -> [Rule] {
        try parseRules(try await json(["policy", "ls", sandbox, "--json"]))
    }

    /// The hosts the sandbox reached or was refused, the latest first.
    public static func requests(of sandbox: String, limit: Int = 200) async throws -> [Request] {
        try parseRequests(try await json(["policy", "log", sandbox, "--json", "--limit", String(limit)]))
    }

    public static func approvals(of sandbox: String) async throws -> [Approval] {
        try parseApprovals(try await json(["policy", "approval", "ls", "--json"]), sandbox: sandbox)
    }

    // MARK: Changing

    /// A rule for this sandbox only: `resources` are hosts, `*.domain` patterns, addresses or CIDRs, with an
    /// optional `:port`.
    public static func add(_ decision: Decision, _ resources: [String], to sandbox: String) async throws {
        let list = resources.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !list.isEmpty else { return }
        try await run(["policy", decision.rawValue, "network", "--sandbox", sandbox, list.joined(separator: ",")])
    }

    public static func remove(_ rule: Rule, from sandbox: String) async throws {
        var arguments = ["policy", "rm", "network", "--force", "--id", rule.id]
        if rule.isSandboxOwn { arguments += ["--sandbox", sandbox] }
        try await run(arguments)
    }

    public static func answer(_ approval: Approval, with option: String) async throws {
        try await run(["policy", "approval", "respond", approval.id, "--option", option])
    }

    // MARK: sbx

    private static func json(_ arguments: [String]) async throws -> Data {
        let result = try await DockerSandboxes.run(arguments, timeout: .seconds(30))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard result.output.contains(where: { $0 == "{" || $0 == "[" }) else { throw HostFailure("sbx sent no JSON: \(result.output.prefix(200))") }
        return DockerSandboxes.jsonPart(of: result.output)
    }

    private static func run(_ arguments: [String]) async throws {
        let result = try await DockerSandboxes.run(arguments, timeout: .seconds(30))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    // MARK: Parsing sbx's JSON

    static func parseRules(_ data: Data) throws -> [Rule] {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["rules"] as? [[String: Any]] ?? []).compactMap { rule in
            guard rule["resource_type"] as? String == "network", let id = rule["id"] as? String,
                  let decision = (rule["decision"] as? String).flatMap(Decision.init(rawValue:)) else { return nil }
            return Rule(id: id, name: rule["name"] as? String ?? id, decision: decision, resources: rule["resources"] as? [String] ?? [],
                        isSandboxOwn: (rule["scope"] as? String ?? "global").hasPrefix("sandbox:"), isEditable: rule["editable"] as? Bool ?? false,
                        createdVia: (rule["provenance"] as? [String: Any])?["created_via"] as? String ?? "")
        }
    }

    static func parseRequests(_ data: Data) throws -> [Request] {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        func list(_ key: String, allowed: Bool) -> [Request] {
            (object?[key] as? [[String: Any]] ?? []).compactMap { entry in
                guard let host = entry["host"] as? String else { return nil }
                return Request(host: host, isAllowed: allowed, count: entry["count"] as? Int ?? 1,
                               firstSeen: date(entry["first_seen"]), lastSeen: date(entry["last_seen"]),
                               reason: allowed ? nil : entry["reason"] as? String)
            }
        }
        return (list("blocked", allowed: false) + list("allowed", allowed: true))
            .sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
    }

    static func parseApprovals(_ data: Data, sandbox: String) throws -> [Approval] {
        let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard entry["sandbox_name"] as? String == sandbox, let id = entry["id"] as? String, let host = entry["title"] as? String else { return nil }
            let options = (entry["options"] as? [[String: Any]] ?? []).compactMap { option -> Approval.Option? in
                guard let id = option["id"] as? String else { return nil }
                return Approval.Option(id: id, label: option["label"] as? String ?? id)
            }
            return Approval(id: id, host: host, detail: entry["detail"] as? String ?? "", createdAt: date(entry["created_at"]), options: options)
        }
        .sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return precise.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
