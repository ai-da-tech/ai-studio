import Foundation

/// A short map of a project's files, from git, for an agent's first message: its folders with how many files of
/// which kind, and the files that say how it builds, tests and ships. An agent new to a session looked its way
/// around with ls, grep and sed — about a third of what a long task spent (the user's t.project, 2026-12-14);
/// a map of a few hundred tokens tells most of that at once. Built once per commit.
public enum ProjectMap {
    /// The map of the repository at `folder`, or of the repositories right under it; nil where there is no git.
    public static func make(folder: String, host: any ProjectHost) async -> String? {
        let script = #"""
        if [ -e .git ]; then set -- .; else set --; for d in */; do [ -e "$d.git" ] && set -- "$@" "${d%/}"; done; fi
        for d in "$@"; do
          echo "@@REPO $d $(git -C "$d" rev-parse --short HEAD 2>/dev/null)"
          git -C "$d" ls-files 2>/dev/null | head -40000
        done
        """#
        guard let output = try? await host.run(script, in: folder, timeout: .seconds(30), limit: 4_000_000).output else { return nil }
        let key = folder + "\n" + output.split(separator: "\n").filter { $0.hasPrefix("@@REPO ") }.joined(separator: "\n")
        if let kept = cache.value(key) { return kept }
        let map = render(output)
        cache.keep(map, for: key)
        return map
    }

    /// The listing `make` reads, as text: `@@REPO <folder> <commit>` lines, each followed by that repository's files.
    public static func render(_ listing: String, lines limit: Int = 70) -> String? {
        var repositories: [(name: String, files: [String])] = []
        for line in listing.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("@@REPO ") {
                let name = line.dropFirst("@@REPO ".count).split(separator: " ").first.map(String.init) ?? "."
                repositories.append((name, []))
            } else if !repositories.isEmpty {
                repositories[repositories.count - 1].files.append(String(line))
            }
        }
        repositories.removeAll { $0.files.isEmpty }
        guard !repositories.isEmpty else { return nil }
        var text = "A map of the project's files, from git (folders with their number of files and main kinds; build, test and CI files). Read it before listing folders, and go to the files it names:"
        let share = max(1, limit / repositories.count)
        for repository in repositories {
            if repositories.count > 1 || repository.name != "." { text += "\n\n\(repository.name)/ (its own git repository)" }
            text += "\n" + tree(repository.files, lines: share)
            let keys = keyFiles(repository.files)
            if !keys.isEmpty { text += "\nBuild, test and CI: " + keys.joined(separator: ", ") }
        }
        return text
    }

    /// Folders down to four levels, the bigger ones first within each, each with its count and main extensions.
    static func tree(_ files: [String], lines limit: Int) -> String {
        final class Node {
            var count = 0
            var kinds: [String: Int] = [:]
            var children: [String: Node] = [:]
        }
        let root = Node()
        for path in files {
            let parts = path.split(separator: "/").map(String.init)
            let kind = parts.last.flatMap { name in name.contains(".") ? String(name.split(separator: ".").last ?? "") : nil } ?? ""
            var node = root
            node.count += 1
            for part in parts.dropLast().prefix(4) {
                let child = node.children[part] ?? Node()
                node.children[part] = child
                child.count += 1
                if !kind.isEmpty { child.kinds[kind, default: 0] += 1 }
                node = child
            }
        }
        // A folder is worth a line when it holds a share of the files; small ones fold into their parent's count.
        let least = max(3, files.count / 150)
        var lines: [String] = []
        func walk(_ node: Node, depth: Int) {
            for (name, child) in node.children.sorted(by: { $0.value.count > $1.value.count || ($0.value.count == $1.value.count && $0.key < $1.key) }) {
                guard lines.count < limit, child.count >= least else { continue }
                let kinds = child.kinds.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                lines.append(String(repeating: "  ", count: depth) + "\(name)/ \(child.count)" + (kinds.isEmpty ? "" : " (\(kinds))"))
                if depth < 3 { walk(child, depth: depth + 1) }
            }
        }
        walk(root, depth: 0)
        let top = files.filter { !$0.contains("/") }
        if !top.isEmpty { lines.insert("./ " + top.prefix(12).joined(separator: ", ") + (top.count > 12 ? ", …" : ""), at: 0) }
        return lines.joined(separator: "\n")
    }

    /// The files that say how the project builds, runs its tests and ships, wherever they are; at most 30.
    static func keyFiles(_ files: [String]) -> [String] {
        let names: Set<String> = ["Makefile", "go.mod", "package.json", "pubspec.yaml", "Cargo.toml", "pyproject.toml", "requirements.txt",
                                  "build.gradle", "build.gradle.kts", "pom.xml", "Package.swift", "Dockerfile", "docker-compose.yml",
                                  "docker-compose.yaml", "compose.yaml", "Taskfile.yml", "justfile", "CLAUDE.md", "AGENTS.md", ".gitlab-ci.yml"]
        let found = files.filter { path in
            let name = (path as NSString).lastPathComponent
            return names.contains(name) || path.hasPrefix(".github/workflows/")
        }
        // The shallow ones first: a monorepo's own Makefile says more than a vendored package's.
        let sorted = found.sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
        return Array(sorted.prefix(30)) + (sorted.count > 30 ? ["…"] : [])
    }

    private static let cache = Kept()

    /// Maps by folder and commits, for the app's run.
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var maps: [String: String?] = [:]

        func value(_ key: String) -> String?? {
            lock.lock()
            defer { lock.unlock() }
            return maps[key]
        }

        func keep(_ map: String?, for key: String) {
            lock.lock()
            defer { lock.unlock() }
            if maps.count > 50 { maps.removeAll() }
            maps[key] = map
        }
    }
}
