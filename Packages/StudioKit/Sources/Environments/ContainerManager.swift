import Foundation

/// Every Apple container on this Mac, AI Studio's and others, for managing them from the host: their state, image,
/// resources and network, the images they're made from and the disk they take. Read through `container … --format
/// json`, leniently, as its fields may grow.
public enum ContainerManager {
    public struct Container: Identifiable, Hashable, Sendable {
        public let name: String
        /// `running`, `stopped`…
        public let state: String
        public let image: String
        public let cpus: Int?
        public let memoryBytes: Int64?
        public let networks: [String]
        /// Its address on its network, while it runs.
        public let address: String?
        public let createdAt: Date?
        /// Apple's image builder, which `container build` starts.
        public let isBuilder: Bool
        public var id: String { name }

        public var isRunning: Bool { state == "running" }
        /// On AI Studio's network, so its way out is the gateway.
        public var usesGateway: Bool { networks.contains(ContainerNetworking.networkName) }
        /// A short image name, without the registry's prefix.
        public var imageTitle: String {
            image.replacingOccurrences(of: "docker.io/library/", with: "").replacingOccurrences(of: "docker.io/", with: "")
        }
    }

    public struct Image: Identifiable, Hashable, Sendable {
        public let name: String
        public let size: Int64
        public let createdAt: Date?
        public var id: String { name }
        public var title: String {
            name.replacingOccurrences(of: "docker.io/library/", with: "").replacingOccurrences(of: "docker.io/", with: "")
        }
    }

    /// What `container system df` counts for images, containers or volumes.
    public struct Usage: Identifiable, Hashable, Sendable {
        public let type: String
        public let total: Int
        public let active: Int
        public let size: Int64
        public let reclaimable: Int64
        public var id: String { type }
    }

    public struct Overview: Sendable {
        public var containers: [Container]
        public var images: [Image]
        public var usage: [Usage]
    }

    public static func overview() async throws -> Overview {
        async let containers = AppleContainers.run(["ls", "--all", "--format", "json"], timeout: .seconds(30), limit: 5_000_000)
        async let images = AppleContainers.run(["image", "ls", "--format", "json"], timeout: .seconds(30), limit: 5_000_000)
        async let usage = AppleContainers.run(["system", "df", "--format", "json"], timeout: .seconds(60))
        let listed = try await containers
        guard listed.status == 0 else { throw AppleContainers.Failure(output: listed.output) }
        return Overview(containers: Self.containers(inList: Data(listed.output.utf8)),
                        images: Self.images(inList: Data(((try? await images)?.output ?? "").utf8)),
                        usage: Self.usage(in: Data(((try? await usage)?.output ?? "").utf8)))
    }

    package static func containers(inList data: Data) -> [Container] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let configuration = entry["configuration"] as? [String: Any] ?? [:]
            guard let name = (configuration["id"] ?? entry["id"]) as? String else { return nil }
            let status = entry["status"] as? [String: Any]
            let state = (status?["state"] as? String ?? entry["status"] as? String ?? "").lowercased()
            let resources = configuration["resources"] as? [String: Any]
            let labels = configuration["labels"] as? [String: String] ?? [:]
            let running = status?["networks"] as? [[String: Any]] ?? []
            let configured = (configuration["networks"] as? [[String: Any]] ?? []).compactMap { $0["network"] as? String }
            return Container(
                name: name, state: state,
                image: (configuration["image"] as? [String: Any])?["reference"] as? String ?? "",
                cpus: (resources?["cpus"] as? NSNumber)?.intValue,
                memoryBytes: (resources?["memoryInBytes"] as? NSNumber)?.int64Value,
                networks: configured.isEmpty ? running.compactMap { $0["network"] as? String } : configured,
                address: (running.first?["ipv4Address"] as? String).map { String($0.split(separator: "/").first ?? "") },
                createdAt: (configuration["creationDate"] as? String).flatMap(date),
                isBuilder: labels["com.apple.container.resource.role"] == "builder"
            )
        }
        .sorted { ($0.isBuilder ? 1 : 0, $0.name) < ($1.isBuilder ? 1 : 0, $1.name) }
    }

    package static func images(inList data: Data) -> [Image] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let configuration = entry["configuration"] as? [String: Any] ?? [:]
            guard let name = configuration["name"] as? String else { return nil }
            let variants = entry["variants"] as? [[String: Any]] ?? []
            let size = variants.reduce(Int64(0)) { $0 + ((($1["size"] as? NSNumber)?.int64Value) ?? 0) }
            return Image(name: name, size: size, createdAt: (configuration["creationDate"] as? String).flatMap(date))
        }
        .sorted { $0.title < $1.title }
    }

    package static func usage(in data: Data) -> [Usage] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return ["images", "containers", "volumes"].compactMap { type in
            guard let entry = object[type] as? [String: Any] else { return nil }
            func number(_ key: String) -> Int64 { (entry[key] as? NSNumber)?.int64Value ?? 0 }
            return Usage(type: type, total: Int(number("total")), active: Int(number("active")), size: number("sizeInBytes"), reclaimable: number("reclaimable"))
        }
    }

    private static func date(_ text: String) -> Date? {
        try? Date(text, strategy: .iso8601)
    }

    // MARK: Actions

    public static func start(_ name: String) async throws {
        _ = try? await ContainerNetworking.prepareGateway()
        try await AppleContainers.checked(["start", name], timeout: .seconds(120))
    }

    public static func stop(_ name: String) async throws {
        try await AppleContainers.checked(["stop", name], timeout: .seconds(60))
    }

    public static func remove(_ name: String) async throws {
        try await AppleContainers.checked(["delete", "--force", name], timeout: .seconds(120))
    }

    /// Removes every stopped container.
    public static func prune() async throws {
        try await AppleContainers.checked(["prune"], timeout: .seconds(300))
    }

    /// Removes the images no container is made from.
    public static func pruneImages() async throws {
        try await AppleContainers.checked(["image", "prune", "--all"], timeout: .seconds(300))
    }
}
