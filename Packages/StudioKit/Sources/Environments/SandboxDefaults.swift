import Foundation

/// What every new Docker Sandbox and Apple container gets unless its project says otherwise: processors, memory,
/// hosts it may or may not reach, and environment variables. Set in Settings → Sandboxes; read when one is made.
public struct SandboxDefaults: Codable, Sendable, Equatable {
    /// Processors; 0 leaves it to sbx (all of this Mac's) or 4 for a container.
    public var cpus: Int
    /// Memory in GiB; 0 leaves it to sbx (half of this Mac's) or 8 for a container.
    public var memoryGiB: Int
    /// Hosts a new sandbox may reach on top of sbx's global policy, as sbx's patterns (`api.example.com`, `*.corp.io`).
    public var allowedHosts: [String]
    /// Hosts it may never reach; a deny wins over any allow.
    public var deniedHosts: [String]
    /// `KEY=VALUE` lines given to every new one; not for secrets, which stay in the keychain.
    public var environment: [String]
    /// How a new Apple container reaches the internet.
    public var containerNetwork: ContainerNetwork
    /// Through the gateway, only the allowed hosts (and the package registries) rather than all but the blocked.
    public var onlyAllowedHosts: Bool

    public enum ContainerNetwork: String, Codable, Sendable, CaseIterable {
        /// On a network that reaches only this Mac, everything through AI Studio's gateway and its hosts.
        case gateway
        /// On the default network, straight to the internet.
        case open
    }

    public init(cpus: Int = 0, memoryGiB: Int = 0, allowedHosts: [String] = [], deniedHosts: [String] = [], environment: [String] = [],
                containerNetwork: ContainerNetwork = .gateway, onlyAllowedHosts: Bool = false) {
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.allowedHosts = allowedHosts
        self.deniedHosts = deniedHosts
        self.environment = environment
        self.containerNetwork = containerNetwork
        self.onlyAllowedHosts = onlyAllowedHosts
    }

    /// Settings saved before the container network was one read as they were, with the gateway.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cpus = try container.decodeIfPresent(Int.self, forKey: .cpus) ?? 0
        memoryGiB = try container.decodeIfPresent(Int.self, forKey: .memoryGiB) ?? 0
        allowedHosts = try container.decodeIfPresent([String].self, forKey: .allowedHosts) ?? []
        deniedHosts = try container.decodeIfPresent([String].self, forKey: .deniedHosts) ?? []
        environment = try container.decodeIfPresent([String].self, forKey: .environment) ?? []
        containerNetwork = try container.decodeIfPresent(ContainerNetwork.self, forKey: .containerNetwork) ?? .gateway
        onlyAllowedHosts = try container.decodeIfPresent(Bool.self, forKey: .onlyAllowedHosts) ?? false
    }

    /// What the gateway lets through.
    public var gatewayPolicy: GatewayPolicy {
        GatewayPolicy(allowed: allowedHosts, denied: deniedHosts, onlyAllowed: onlyAllowedHosts)
    }

    public static let key = "SandboxDefaults"

    public static var current: SandboxDefaults {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(SandboxDefaults.self, from: $0) } ?? SandboxDefaults() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    /// Lines as typed: trimmed, the empty ones gone, each once.
    public static func lines(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "\n" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The variables that are `KEY=VALUE` or a bare `KEY`, with a name a shell takes.
    var validEnvironment: [String] {
        environment.filter { line in
            let name = line.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
            return !name.isEmpty && name.first.map { $0.isLetter || $0 == "_" } == true && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
    }

    /// `sbx create`'s flags for these defaults.
    public var sandboxArguments: [String] {
        var arguments: [String] = []
        if cpus > 0 { arguments += ["--cpus", String(cpus)] }
        if memoryGiB > 0 { arguments += ["--memory", "\(memoryGiB)g"] }
        arguments += deniedHosts.flatMap { ["--deny-network", $0] }
        arguments += validEnvironment.flatMap { ["-e", $0] }
        return arguments
    }

    /// `container run`'s flags for these defaults.
    public var containerArguments: [String] {
        ["--cpus", String(cpus > 0 ? cpus : 4), "--memory", "\(memoryGiB > 0 ? memoryGiB : 8)G"] + validEnvironment.flatMap { ["--env", $0] }
    }
}
