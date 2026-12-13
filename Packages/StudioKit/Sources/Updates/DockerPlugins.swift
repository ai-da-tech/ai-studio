import Foundation

/// Docker's CLI plugins a run needs — `docker compose` and `docker buildx` — downloaded from Docker's GitHub
/// releases (their SHA-256 checked) when `docker` has none that works, and linked into `~/.docker/cli-plugins`,
/// where `docker` looks for its own; so they work in Terminal too, with any engine — Colima, AI Studio's,
/// Docker Desktop. A plugin that works is never replaced; a link Docker Desktop left behind, pointing at an app
/// that is gone, is.
public enum DockerPlugins {
    public enum Plugin: String, CaseIterable, Sendable {
        case compose, buildx

        /// The program's name, as `docker` looks for it.
        public var command: String { "docker-\(rawValue)" }

        public var title: String {
            switch self {
            case .compose: "Docker Compose"
            case .buildx: "Docker Buildx"
            }
        }

        var repository: String { "docker/\(rawValue)" }

        func asset(_ tag: String) -> String {
            switch self {
            case .compose: "docker-compose-darwin-aarch64"
            case .buildx: "buildx-\(tag).darwin-arm64"
            }
        }

        func tool(folder: URL? = nil) -> ReleaseTool {
            let plugin = self
            if let folder { return ReleaseTool(repository: repository, command: command, folder: folder) { plugin.asset($0) } }
            return ReleaseTool(repository: repository, command: command, folder: "tools/\(command)") { plugin.asset($0) }
        }
    }

    /// AI Studio's copy of each, as Containers → AI Studio's Engine shows and updates it.
    public static func compose(in folder: URL? = nil) -> ReleaseTool { Plugin.compose.tool(folder: folder) }
    public static func buildx(in folder: URL? = nil) -> ReleaseTool { Plugin.buildx.tool(folder: folder) }

    /// `docker`'s own folder for a user's plugins.
    public static var userFolder: URL { URL.homeDirectory.appending(path: ".docker/cli-plugins") }

    /// Folders Docker's packages put plugins in, which `docker` also reads (Homebrew's through its config).
    public static let systemFolders = ["/opt/homebrew/lib/docker/cli-plugins", "/usr/local/lib/docker/cli-plugins",
                                "/usr/libexec/docker/cli-plugins", "/usr/lib/docker/cli-plugins"]

    /// A working copy of the plugin `docker` would find: an executable file in its folder (a link followed), or
    /// in a package's folder; nil when there is none, or only a dangling link.
    public static func found(_ plugin: Plugin, userFolder: URL = userFolder, systemFolders: [String] = systemFolders) -> URL? {
        let manager = FileManager.default
        let own = userFolder.appending(path: plugin.command)
        if manager.isExecutableFile(atPath: own.resolvingSymlinksInPath().path(percentEncoded: false)) { return own }
        for folder in systemFolders {
            let path = (folder as NSString).appendingPathComponent(plugin.command)
            if manager.isExecutableFile(atPath: path) { return URL(filePath: path) }
        }
        return nil
    }

    /// The plugin installed if `docker` has none that works; returns what it did, nil when nothing was needed.
    @discardableResult
    public static func ensure(_ plugin: Plugin, userFolder: URL = userFolder, toolFolder: URL? = nil,
                              transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> String? {
        if found(plugin, userFolder: userFolder) != nil { return nil }
        let tool = plugin.tool(folder: toolFolder)
        let installed: ReleaseTool.Installed
        if let have = tool.installed() {
            installed = have
        } else {
            installed = try await tool.install(try await tool.latest(transport: transport), transport: transport)
        }
        try link(installed.executable, as: plugin, in: userFolder)
        return "\(plugin.title) \(installed.tag)"
    }

    /// Links the program where `docker` looks, in place of a dangling link only.
    static func link(_ executable: URL, as plugin: Plugin, in folder: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let place = folder.appending(path: plugin.command)
        if let target = try? manager.destinationOfSymbolicLink(atPath: place.path(percentEncoded: false)) {
            guard !manager.fileExists(atPath: (target as NSString).isAbsolutePath ? target : folder.appending(path: target).path(percentEncoded: false)) else {
                throw UpdateError("\(place.path(percentEncoded: false)) is there already.")
            }
            try manager.removeItem(at: place)
        } else if manager.fileExists(atPath: place.path(percentEncoded: false)) {
            throw UpdateError("\(place.path(percentEncoded: false)) is there already, and doesn’t run.")
        }
        try manager.createSymbolicLink(at: place, withDestinationURL: executable)
    }

    /// The plugins a command line uses.
    public static func needed(by script: String) -> [Plugin] {
        var plugins: [Plugin] = []
        if script.contains("docker compose ") { plugins.append(.compose) }
        if script.contains("docker build ") || script.contains("docker buildx ") { plugins.append(.buildx) }
        return plugins
    }
}
