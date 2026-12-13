import Foundation

/// Apple containers' networks and AI Studio's gateway to them. A container made with the gateway joins
/// `ai-studio`, a network that reaches only this Mac — no internet, no DNS — so everything it fetches goes through
/// the gateway, under the hosts in Sandboxes → Defaults. Agents' API keys go through it on any network.
public enum ContainerNetworking {
    /// AI Studio's host-only network.
    public static let networkName = "ai-studio"
    /// The gateway's port, kept: containers are given it when they're made.
    public static let portKey = "containerGateway.port"

    public struct Network: Sendable, Equatable {
        public let name: String
        public let gateway: String
        public let subnet: String
        public let isHostOnly: Bool
    }

    /// `container network ls --format json`, read leniently.
    package static func networks(inList data: Data) -> [Network] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let configuration = entry["configuration"] as? [String: Any]
            let status = entry["status"] as? [String: Any]
            guard let name = (entry["id"] ?? configuration?["name"]) as? String,
                  let gateway = status?["ipv4Gateway"] as? String, let subnet = status?["ipv4Subnet"] as? String else { return nil }
            return Network(name: name, gateway: gateway, subnet: subnet, isHostOnly: (configuration?["mode"] as? String) == "hostOnly")
        }
    }

    public static func networks() async throws -> [Network] {
        let result = try await AppleContainers.run(["network", "ls", "--format", "json"], timeout: .seconds(30))
        guard result.status == 0 else { throw AppleContainers.Failure(output: result.output) }
        return networks(inList: Data(result.output.utf8))
    }

    /// AI Studio's network, made the first time.
    public static func ensureNetwork() async throws -> Network {
        if let network = try await networks().first(where: { $0.name == networkName }) { return network }
        try await AppleContainers.checked(["network", "create", "--internal", "--label", "tech.ai-da.studio=gateway", networkName], timeout: .seconds(60))
        guard let network = try await networks().first(where: { $0.name == networkName }) else {
            throw AppleContainers.Failure(output: String(localized: "The container network \(networkName) wasn’t made."))
        }
        return network
    }

    /// Starts the gateway on its kept port (once), lets every container network in and gives it the hosts from
    /// Settings; returns its port.
    @discardableResult
    public static func prepareGateway(_ gateway: ContainerGateway = .shared) async throws -> UInt16 {
        gateway.update(policy: SandboxDefaults.current.gatewayPolicy)
        gateway.allow(try await networks().compactMap { ContainerGateway.Subnet($0.subnet) })
        if let port = gateway.port { return port }
        let kept = UInt16(exactly: UserDefaults.standard.integer(forKey: portKey)) ?? 0
        let port: UInt16
        do {
            port = try await gateway.start(port: kept)
        } catch where kept != 0 {
            // Taken by something else since: another one, which containers made from now on are given.
            port = try await gateway.start(port: 0)
        }
        UserDefaults.standard.set(Int(port), forKey: portKey)
        return port
    }

    /// What a container on the gateway's network is given: the gateway as its proxy for every program that reads
    /// these, Node's included, and this Mac itself left out.
    public static func proxyEnvironment(gateway: String, port: UInt16) -> [String] {
        let proxy = "http://\(gateway):\(port)"
        let bypass = "localhost,127.0.0.1,\(gateway)"
        return ["HTTP_PROXY=\(proxy)", "HTTPS_PROXY=\(proxy)", "http_proxy=\(proxy)", "https_proxy=\(proxy)",
                "NO_PROXY=\(bypass)", "no_proxy=\(bypass)", "NODE_USE_ENV_PROXY=1"]
    }

    /// Keeps the proxy for commands run with sudo, which otherwise starts them without it — `sudo apt-get` included.
    static let sudoKeepsProxy = """
    if command -v sudo >/dev/null 2>&1 && [ -d /etc/sudoers.d ]; then \
    echo 'Defaults env_keep += "HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy NODE_USE_ENV_PROXY"' | sudo tee /etc/sudoers.d/ai-studio-proxy >/dev/null \
    && sudo chmod 440 /etc/sudoers.d/ai-studio-proxy; fi
    """

    /// The address a running container reaches this Mac at.
    public static func gateway(of container: String) async -> String? {
        guard let result = try? await AppleContainers.run(["ls", "--all", "--format", "json"], timeout: .seconds(30)), result.status == 0 else { return nil }
        return gateway(of: container, inList: Data(result.output.utf8))
    }

    package static func gateway(of container: String, inList data: Data) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        for entry in list where ((entry["configuration"] as? [String: Any])?["id"] ?? entry["id"]) as? String == container {
            let networks = (entry["status"] as? [String: Any])?["networks"] as? [[String: Any]] ?? []
            return networks.first?["ipv4Gateway"] as? String
        }
        return nil
    }
}
