import Foundation

/// The virtual machines AI Studio starts — its Docker Sandboxes with sbx's kit builder, its Apple containers with
/// Apple's image builder — stopped together, for when AI Studio quits. Others' sandboxes and containers stay as
/// they are; what is stopped keeps its files and starts again when a project needs it.
public enum IsolatedPlaces {
    /// AI Studio's own: its projects', its agents' and its login sandboxes are all named so.
    static let prefix = "ai-studio-"

    /// Stops whatever of AI Studio's runs, all at once; what doesn't stop in time is left.
    public static func stopAll(timeout: Duration = .seconds(30)) async {
        SandboxKeepAlive.shared.releaseAll()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await stopSandboxes(timeout: timeout) }
            group.addTask { await stopContainers(timeout: timeout) }
        }
    }

    /// The running sbx sandboxes to stop, from `sbx ls --json`.
    package static func sandboxesToStop(inList data: Data) -> [String] {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            guard let name = entry["name"] as? String, (entry["status"] as? String)?.lowercased() == "running" else { return nil }
            return name.hasPrefix(prefix) || name == SandboxManager.builder ? name : nil
        }
    }

    /// The running Apple containers to stop, from `container ls --all --format json`.
    package static func containersToStop(inList data: Data) -> [String] {
        AppleContainers.states(inList: data).filter { $0.key.hasPrefix(prefix) && $0.value == "running" }.map(\.key).sorted()
    }

    /// Whether quitting stops the engines themselves — sandboxd and Apple's container services — not only
    /// AI Studio's sandboxes and containers in them (the user, 2026-12-15).
    public static let stopsEnginesOnQuitKey = "sandboxes.stopEnginesOnQuit"

    /// Starts the engines that are installed and stopped: Apple's container services here; sbx's daemon starts
    /// with the sandboxes (`SandboxManager.startAll`). Nothing large is fetched: without its kernel, Apple's
    /// services wait for their first start on the Sandboxes page.
    public static func startAppleServices() async {
        guard AppleContainers.executable != nil, case .stopped = await AppleContainers.status() else { return }
        try? await AppleContainers.startSystem(installingKernel: false)
    }

    /// Stops sandboxd and Apple's container services, with everything running in them, side by side.
    public static func stopEngines(timeout: Duration = .seconds(30)) async {
        SandboxKeepAlive.shared.releaseAll()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                guard DockerSandboxes.executable != nil, await DockerSandboxes.status() == .running else { return }
                try? await DockerSandboxes.stopDaemon(timeout: timeout)
            }
            group.addTask {
                guard AppleContainers.executable != nil, await AppleContainers.status() == .running else { return }
                // The builder first: it is a container too, but outlives `system stop` on some versions.
                _ = try? await AppleContainers.run(["builder", "stop"], timeout: timeout)
                try? await AppleContainers.stopSystem(timeout: timeout)
            }
        }
    }

    private static func stopSandboxes(timeout: Duration) async {
        guard DockerSandboxes.executable != nil, await DockerSandboxes.status() == .running,
              let list = try? await DockerSandboxes.json(["ls", "--json"], timeout: .seconds(15)) else { return }
        await withTaskGroup(of: Void.self) { group in
            for name in sandboxesToStop(inList: list) {
                group.addTask { _ = try? await DockerSandboxes.run(["stop", name], timeout: timeout) }
            }
        }
    }

    private static func stopContainers(timeout: Duration) async {
        guard AppleContainers.executable != nil, await AppleContainers.status() == .running,
              let listed = try? await AppleContainers.run(["ls", "--all", "--format", "json"], timeout: .seconds(15)), listed.status == 0 else { return }
        await withTaskGroup(of: Void.self) { group in
            for name in containersToStop(inList: Data(listed.output.utf8)) {
                group.addTask { _ = try? await AppleContainers.run(["stop", name], timeout: timeout) }
            }
            // Apple's image builder runs on after a build until stopped.
            group.addTask { _ = try? await AppleContainers.run(["builder", "stop"], timeout: timeout) }
        }
    }
}
