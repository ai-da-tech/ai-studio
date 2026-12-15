import AgentKit
import Foundation

/// Where a program's sources are on this Mac and where they were when it was built — launch.json's `sourceFileMap`,
/// build path to local folder — for an adapter that doesn't read the map itself: netcoredbg takes breakpoints by the
/// path in the program's PDBs and gives frames by it, so AI Studio turns its paths into those and back. Checked
/// against netcoredbg 3.1.3 in a container: a breakpoint by the local path with the map given was passed by.
struct SourceMap: Sendable, Equatable {
    /// Build path and local path, the longest build path first. The local path is the real one where it resolves:
    /// `${workspaceFolder}` may be `/tmp/…` while the editor gives a project on this Mac its breakpoints by
    /// `/private/tmp/…`; `written` is the path as the configuration had it.
    private(set) var pairs: [(remote: String, local: String, written: String)]

    static func == (a: SourceMap, b: SourceMap) -> Bool {
        a.pairs.map(\.remote) == b.pairs.map(\.remote) && a.pairs.map(\.local) == b.pairs.map(\.local)
    }

    /// The map a configuration of `type` needs AI Studio to apply: coreclr's, which netcoredbg ignores.
    init(_ arguments: JSONValue, type: String) {
        guard type == "coreclr", case .object(let map)? = arguments["sourceFileMap"] else { pairs = []; return }
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        pairs = map.compactMap { remote, local in
            guard let local = local.stringValue, !remote.isEmpty, !local.isEmpty else { return nil }
            let written = trimmed(local)
            return (trimmed(remote), Self.real(written) ?? written, written)
        }.sorted { $0.remote.count > $1.remote.count }
    }

    /// The configuration's map, and for one moved to a copy on this Mac (`onMacCopy`) the copy as the build path
    /// of the project's folder.
    init(_ configuration: DebugConfiguration) {
        self.init(configuration.arguments, type: configuration.type)
        if let copied = configuration.copied {
            pairs = (pairs + [(copied.copy, copied.folder, copied.folder)]).sorted { $0.remote.count > $1.remote.count }
            // Tools name the copy by either path where a link leads to it — `/tmp/…` or `/private/tmp/…`: frames
            // by the other come back to the project too.
            let other = copied.copy.hasPrefix("/private/") ? String(copied.copy.dropFirst("/private".count)) : "/private" + copied.copy
            if other != copied.copy, FileManager.default.fileExists(atPath: other) { aliases = [(other, copied.folder)] }
        }
    }

    /// Other build paths of the same folders, for `local` alone.
    private var aliases: [(remote: String, local: String)] = []

    var isEmpty: Bool { pairs.isEmpty }

    /// A path on this Mac as the program knows it.
    func remote(_ path: String) -> String {
        for pair in pairs.sorted(by: { $0.local.count > $1.local.count }) {
            if let rest = Self.rest(of: path, under: pair.local) ?? Self.rest(of: path, under: pair.written) { return Self.joined(pair.remote, rest) }
        }
        return path
    }

    /// A path the program gives as it is on this Mac.
    func local(_ path: String) -> String {
        for pair in pairs {
            if let rest = Self.rest(of: path, under: pair.remote) { return Self.joined(pair.local, rest) }
        }
        for alias in aliases {
            if let rest = Self.rest(of: path, under: alias.remote) { return Self.joined(alias.local, rest) }
        }
        return path
    }

    /// `rest` — "" or "/…" — under `folder`; under "/" it is the path itself.
    private static func joined(_ folder: String, _ rest: String) -> String {
        folder == "/" ? (rest.isEmpty ? "/" : rest) : folder + rest
    }

    /// The folder's path with its links resolved, nil when it isn't on this Mac.
    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// What follows `folder` in `path` — "" for the folder itself, "/…" under it — or nil when it isn't there.
    private static func rest(of path: String, under folder: String) -> String? {
        if path == folder { return "" }
        let prefix = folder == "/" ? "/" : folder + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return "/" + path.dropFirst(prefix.count)
    }
}
