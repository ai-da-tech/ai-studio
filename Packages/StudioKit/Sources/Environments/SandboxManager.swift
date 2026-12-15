import Foundation

/// Every Docker Sandbox on this Mac and what sbx keeps for them, for managing them from the host: the sandboxes
/// with their state and size, the images they're made from, the disk they take, and sbx's kit builder, whose build
/// cache grows with every kit it builds. Read through `sbx … --json`, leniently, as its fields may grow.
public enum SandboxManager {
    public struct Sandbox: Identifiable, Hashable, Sendable {
        public let name: String
        public let agent: String
        /// sbx's word: `running`, `stopped`…
        public let status: String
        public let workspaces: [String]
        public let createdAt: Date?
        public let lastUsedAt: Date?
        public let cpus: Int?
        public let memoryMiB: Int?
        /// The disk its container takes, from `sbx df`.
        public var size: Int64?
        public var id: String { name }

        public var isRunning: Bool { status == "running" }
        /// sbx's own sandbox that builds kits.
        public var isBuilder: Bool { name == SandboxManager.builder }
    }

    /// One line of `sbx df`: images, containers or volumes.
    public struct Usage: Identifiable, Hashable, Sendable {
        public let type: String
        public let count: Int
        public let active: Int
        public let size: Int64
        public let reclaimable: Int64
        public var id: String { type }
    }

    public struct Image: Identifiable, Hashable, Sendable {
        public let id: String
        public let names: [String]
        /// What removing it frees: the layers no other image shares.
        public let uniqueSize: Int64
        public let size: Int64
        /// Sandboxes made from it, stopped ones included.
        public let containers: Int
        public let createdAt: Date?

        public var isUnused: Bool { containers == 0 }
        /// A short name: the tag, without the registry's long prefix.
        public var title: String {
            guard let name = names.first else { return String(id.replacingOccurrences(of: "sha256:", with: "").prefix(12)) }
            return name.replacingOccurrences(of: "docker.io/library/", with: "").replacingOccurrences(of: "docker.io/", with: "")
        }
    }

    public struct Overview: Sendable {
        public var sandboxes: [Sandbox]
        public var usage: [Usage]
        public var images: [Image]
    }

    /// What `sbx inspect` tells beyond the list.
    public struct Details: Hashable, Sendable {
        public let kits: [String]
        public let image: String?
        public let network: String?
        public let sessions: Int?
        public let version: String?
    }

    /// The builder sandbox's name.
    public static let builder = "sbx-kit-builder"

    // MARK: Reading

    public static func overview() async throws -> Overview {
        async let list = DockerSandboxes.json(["ls", "--json"], timeout: .seconds(20))
        async let disk = DockerSandboxes.json(["df", "--json"], timeout: .seconds(60))
        let listed = try await list
        let used = (try? await disk) ?? Data("{}".utf8)
        return parse(list: listed, disk: used)
    }

    package static func parse(list: Data, disk: Data) -> Overview {
        let entries = (try? JSONSerialization.jsonObject(with: list)) as? [[String: Any]] ?? []
        let usage = (try? JSONSerialization.jsonObject(with: disk)) as? [String: Any] ?? [:]
        var sizes: [String: Int64] = [:]
        for container in usage["containers"] as? [[String: Any]] ?? [] {
            if let name = container["name"] as? String, let size = number(container["size"]) { sizes[name] = size }
        }
        let sandboxes = entries.compactMap { entry -> Sandbox? in
            guard let name = entry["name"] as? String else { return nil }
            return Sandbox(
                name: name, agent: entry["agent"] as? String ?? "", status: (entry["status"] as? String ?? "").lowercased(),
                workspaces: entry["workspaces"] as? [String] ?? [], createdAt: date(entry["created_at"]), lastUsedAt: date(entry["last_used_at"]),
                cpus: number(entry["cpus"]).map(Int.init), memoryMiB: number(entry["memory_mib"]).map(Int.init), size: sizes[name]
            )
        }
        let summaries = (usage["summaries"] as? [[String: Any]] ?? []).compactMap { line -> Usage? in
            guard let type = line["type"] as? String else { return nil }
            return Usage(type: type, count: number(line["total_count"]).map(Int.init) ?? 0, active: number(line["active"]).map(Int.init) ?? 0,
                         size: number(line["size"]) ?? 0, reclaimable: number(line["reclaimable"]) ?? 0)
        }
        let images = (usage["images"] as? [[String: Any]] ?? []).compactMap { image -> Image? in
            guard let id = image["id"] as? String else { return nil }
            return Image(id: id, names: image["names"] as? [String] ?? [], uniqueSize: number(image["unique_size"]) ?? 0, size: number(image["size"]) ?? 0,
                         containers: number(image["containers"]).map(Int.init) ?? 0, createdAt: date(image["created_at"]))
        }
        return Overview(sandboxes: sandboxes, usage: summaries, images: images.sorted { $0.uniqueSize > $1.uniqueSize })
    }

    public static func details(_ name: String) async throws -> Details {
        parseDetails(try await DockerSandboxes.json(["inspect", name, "--json"], timeout: .seconds(20)))
    }

    package static func parseDetails(_ data: Data) -> Details {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let policy = object["network_policy"] as? [String: Any]
        return Details(kits: object["kits"] as? [String] ?? [], image: object["image"] as? String, network: policy?["scope"] as? String,
                       sessions: number(object["sessions"]).map(Int.init), version: object["created_version"] as? String)
    }

    // MARK: Changing

    /// Starts a stopped sandbox: sbx starts one to run a command in it.
    /// Starts the sandbox and keeps it running while AI Studio is open (`SandboxKeepAlive`).
    public static func start(_ name: String) async throws {
        try await DockerSandboxes.checked(["exec", name, "true"], timeout: .seconds(120))
        SandboxKeepAlive.shared.hold(name)
    }

    /// Whether AI Studio starts the sandboxes when it opens (Sandboxes → Start at Launch); on unless turned off.
    public static let startAtLaunchKey = "sandboxes.startAtLaunch"

    /// Starts sbx's daemon when it doesn't run, then every stopped sandbox but the kit builder, one after another;
    /// what didn't start is returned by name. Sandboxes stood stopped after every restart, and a task's agent had
    /// to wait for its own (the user, 2026-12-14).
    @discardableResult
    public static func startAll() async -> [String: String] {
        guard DockerSandboxes.executable != nil else { return [:] }
        if case .stopped = await DockerSandboxes.status() {
            do { try await DockerSandboxes.startDaemon() } catch { return ["sandboxd": error.localizedDescription] }
        }
        guard let listed = try? await overview().sandboxes else { return [:] }
        var failed: [String: String] = [:]
        for sandbox in listed where !sandbox.isRunning && sandbox.name != builder {
            do { try await start(sandbox.name) } catch { failed[sandbox.name] = error.localizedDescription }
        }
        return failed
    }

    public static func stop(_ name: String) async throws {
        SandboxKeepAlive.shared.release(name)
        try await DockerSandboxes.checked(["stop", name], timeout: .seconds(60))
    }

    /// Removes a sandbox with what's inside it; the folders it was made from stay on the Mac.
    public static func remove(_ name: String) async throws {
        SandboxKeepAlive.shared.release(name)
        try await DockerSandboxes.checked(["rm", "--force", name], timeout: .seconds(120))
    }

    /// The stopped sandboxes `prune` would remove.
    public static func prunable() async throws -> [String] {
        parsePrunable(try await DockerSandboxes.json(["prune", "--dry-run", "--json"], timeout: .seconds(30)))
    }

    package static func parsePrunable(_ data: Data) -> [String] {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (object["would_remove"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /// Removes every stopped sandbox.
    public static func prune() async throws {
        try await DockerSandboxes.checked(["prune", "--force"], timeout: .seconds(600))
    }

    /// Removes images; says which couldn't go, with why.
    public static func remove(images: [Image]) async -> [String] {
        var failures: [String] = []
        for image in images {
            do {
                try await DockerSandboxes.checked(["template", "rm", "--force", image.id], timeout: .seconds(120))
            } catch {
                failures.append("\(image.title): \(error.localizedDescription)")
            }
        }
        return failures
    }

    /// The kit builder's build cache, as its Docker says it (`7.77GB`); nil without a builder. Starts the builder.
    public static func builderCache() async throws -> String? {
        let output = try await DockerSandboxes.checked(["exec", builder, "docker", "system", "df", "--format", "{{json .}}"], timeout: .seconds(120))
        return parseBuilderCache(output)
    }

    package static func parseBuilderCache(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  object["Type"] as? String == "Build Cache" else { continue }
            return object["Size"] as? String
        }
        return nil
    }

    /// Empties the kit builder's build cache — its disk is 10 GB, and a kit fails to build when it is full. Kits
    /// already made stay; the next new one builds from scratch. The cache is the `default` builder's: pruning
    /// `sbx-builder` or plain `docker builder prune` frees nothing.
    public static func clearBuilderCache() async throws {
        try await DockerSandboxes.checked(["exec", builder, "sh", "-c",
                                           "docker buildx prune --builder default -af >/dev/null 2>&1; docker builder prune -af >/dev/null 2>&1; true"],
                                          timeout: .seconds(600))
    }

    // MARK: Values

    private static func number(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: number.int64Value
        case let text as String: Int64(text)
        default: nil
        }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
