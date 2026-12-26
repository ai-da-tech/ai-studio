import Foundation

/// Discovery checks many optional paths. One sandbox exec can answer all of them, including misses.
/// A failed or oversized batch falls back to the ordinary host operations.
package struct DiscoveryBatch: Sendable {
    private let host: any ProjectHost
    private let snapshot: Snapshot?

    private struct Snapshot: Decodable {
        let files: [String: Data]
        let directories: [String: [String]]
    }

    package init(on host: any ProjectHost, files: [String] = [], directories: [String] = []) async {
        self.host = host
        guard let sandbox = host as? SandboxHost, files.count + directories.count > 1,
              let input = try? JSONEncoder().encode([Array(Set(files)), Array(Set(directories))]),
              let result = try? await DockerSandboxes.run(
                ["exec", "-i", sandbox.name, "python3", "-I", "-S", "-c", Self.collect],
                timeout: .seconds(30), input: input, limit: 8_000_000),
              result.status == 0, !result.timedOut else {
            snapshot = nil
            return
        }
        snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(result.output.utf8))
    }

    package func read(_ path: String) async -> Data? {
        if let snapshot { return snapshot.files[path] }
        return try? await host.read(path)
    }

    package func list(_ path: String) async -> [String] {
        if let snapshot { return snapshot.directories[path] ?? [] }
        return (try? await host.list(path)) ?? []
    }

    // Paths travel as JSON on stdin, never as shell commands. Limit memory before encoding.
    private static let collect = """
    import base64, json, os, sys
    files, directories = json.load(sys.stdin)
    result = {"files": {}, "directories": {}}
    remaining = 5000000
    for path in files:
        try:
            if not os.path.isfile(path): continue
            with open(path, "rb") as f: data = f.read(remaining + 1)
            remaining -= len(data)
            if remaining < 0: sys.exit(1)
            result["files"][path] = base64.b64encode(data).decode("ascii")
        except OSError: pass
    for path in directories:
        try:
            entries = []
            with os.scandir(path) as items:
                for item in items:
                    remaining -= len(item.name) + 1
                    if remaining < 0: sys.exit(1)
                    entries.append(item.name + ("/" if item.is_dir(follow_symlinks=False) else ""))
            result["directories"][path] = entries
        except OSError: pass
    json.dump(result, sys.stdout)
    """
}
