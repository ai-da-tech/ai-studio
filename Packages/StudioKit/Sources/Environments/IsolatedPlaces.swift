import Foundation

/// The virtual machines AI Studio starts — its Docker Sandboxes with sbx's kit builder — stopped together, for when
/// AI Studio quits. Others' sandboxes stay as they are; what is stopped keeps its files and starts again when a
/// project needs it.
public enum IsolatedPlaces {
    /// AI Studio's own: its projects', its agents' and its login sandboxes are all named so.
    static let prefix = "ai-studio-"

    /// Stops whatever of AI Studio's runs, all at once; what doesn't stop in time is left.
    public static func stopAll(timeout: Duration = .seconds(30)) async {
        SandboxKeepAlive.shared.releaseAll()
        await stopSandboxes(timeout: timeout)
    }

    /// The running sbx sandboxes to stop, from `sbx ls --json`.
    package static func sandboxesToStop(inList data: Data) -> [String] {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            guard let name = entry["name"] as? String, (entry["status"] as? String)?.lowercased() == "running" else { return nil }
            return name.hasPrefix(prefix) || name == SandboxManager.builder ? name : nil
        }
    }

    /// Whether quitting stops the engine itself — sandboxd — not only AI Studio's sandboxes in it (the user,
    /// 2026-12-15).
    public static let stopsEnginesOnQuitKey = "sandboxes.stopEnginesOnQuit"

    /// Stops sandboxd, with everything running in it.
    public static func stopEngines(timeout: Duration = .seconds(30)) async {
        SandboxKeepAlive.shared.releaseAll()
        guard DockerSandboxes.executable != nil, await DockerSandboxes.status() == .running else { return }
        try? await DockerSandboxes.stopDaemon(timeout: timeout)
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
}
