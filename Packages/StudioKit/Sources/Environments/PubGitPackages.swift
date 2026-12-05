import BuiltinTools
import CryptoKit
import Foundation

/// A Dart or Flutter project's packages from git — a company's GitLab, as often as not — for its sandbox or
/// container, where neither the credentials nor, often, the server can be reached. pub keeps a mirror of each
/// such repository on this Mac (`~/.pub-cache/git/cache`); the mirrors for the project's git hosts go in, and git
/// there is told to take those URLs from them (`url.<mirror>.insteadOf`). Only the repositories go: a URL with a
/// login in it is cleaned in the copy.
public enum PubGitPackages {
    static let folder = ".cache/ai-studio/pub-git"

    /// The hosts of the `git:` dependencies in `pubspec.yaml` text (`url: https://gitlab.example.com/…`, or the
    /// short `git: https://…`).
    static func gitHosts(inPubspec text: String) -> Set<String> {
        Set(text.matches(of: /(?:url:|git:)\s*['"]?(?:https?|ssh):\/\/(?:[^@\/'"\s]+@)?([A-Za-z0-9.-]+)/).map { String($0.1).lowercased() })
    }

    /// A URL without the login in it.
    static func clean(_ url: String) -> String {
        url.replacing(/:\/\/[^@\/]+@/, with: "://")
    }

    /// The mirrors to bring: by URL, the most recently fetched one, for the hosts asked.
    static func mirrors(in cache: URL, hosts: Set<String>) async -> [(url: String, folder: URL)] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var chosen: [String: (folder: URL, date: Date)] = [:]
        for folder in entries {
            guard let output = try? await ProcessRunner.run("/usr/bin/git", ["-C", folder.path(percentEncoded: false), "config", "remote.origin.url"], timeout: .seconds(10)),
                  output.status == 0 else { continue }
            let url = clean(output.output.trimmingCharacters(in: .whitespacesAndNewlines))
            guard let host = URLComponents(string: url)?.host?.lowercased(), hosts.contains(host) else { continue }
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let known = chosen[url], known.date >= date { continue }
            chosen[url] = (folder, date)
        }
        return chosen.map { ($0.key, $0.value.folder) }.sorted { $0.url < $1.url }
    }

    /// Brings the mirrors of the git hosts the project's `pubspec.yaml` files name (those in `folders` and a level
    /// or two down) into `host` when it has git and they changed since last time; returns whether it did.
    @discardableResult
    public static func bring(_ folders: [String], to host: any ProjectHost) async -> Bool {
        var hosts = Set<String>()
        for folder in folders {
            for pubspec in pubspecs(under: URL(filePath: folder)) {
                hosts.formUnion(gitHosts(inPubspec: (try? String(contentsOf: pubspec, encoding: .utf8)) ?? ""))
            }
        }
        guard !hosts.isEmpty else { return false }
        let cache = URL(filePath: ProcessInfo.processInfo.environment["PUB_CACHE"] ?? NSHomeDirectory() + "/.pub-cache").appending(path: "git/cache")
        let mirrors = await mirrors(in: cache, hosts: hosts)
        guard !mirrors.isEmpty else { return false }
        guard let home = try? await host.run("command -v git >/dev/null && printf %s \"$HOME\"", in: "/", timeout: .seconds(30)),
              home.status == 0, !home.output.isEmpty else { return false }
        let target = "\(home.output)/\(folder)"
        let signature = signature(of: mirrors)
        if let data = try? await host.read("\(target)/.signature"), String(decoding: data, as: UTF8.self) == signature { return false }
        let archive = FileManager.default.temporaryDirectory.appending(path: "ai-studio-pub-git-\(UUID().uuidString.prefix(8)).tgz")
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let tar = try? await ProcessRunner.run("/usr/bin/tar", ["-czf", archive.path(percentEncoded: false), "-C", cache.path(percentEncoded: false)] + mirrors.map(\.folder.lastPathComponent),
                                                     environment: ["COPYFILE_DISABLE": "1"], timeout: .seconds(180)),
              tar.status == 0, let data = try? Data(contentsOf: archive) else { return false }
        var script = [
            "rm -rf \(Shell.quote(target))", "mkdir -p \(Shell.quote(target))",
            "tar -xzf \(Shell.quote(target + ".tgz")) -C \(Shell.quote(target)) 2>/dev/null", "rm -f \(Shell.quote(target + ".tgz"))",
        ]
        for mirror in mirrors {
            let path = "\(target)/\(mirror.folder.lastPathComponent)"
            script.append("git -C \(Shell.quote(path)) config remote.origin.url \(Shell.quote(mirror.url))")
            script.append("git config --global --replace-all \(Shell.quote("url.\(path).insteadOf")) \(Shell.quote(mirror.url))")
        }
        do {
            try await host.write(data, to: target + ".tgz")
            let result = try await host.run(script.joined(separator: " && "), in: "/", timeout: .seconds(180))
            guard result.status == 0 else { return false }
            try await host.write(Data(signature.utf8), to: "\(target)/.signature")
            return true
        } catch {
            return false
        }
    }

    static func pubspecs(under root: URL, depth: Int = 3) -> [URL] {
        var found: [URL] = []
        let file = root.appending(path: "pubspec.yaml")
        if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { found.append(file) }
        guard depth > 0 else { return found }
        let skipped: Set<String> = [".git", "build", ".dart_tool", "node_modules", "Pods", "ios", "android", "macos", "linux", "windows", "web"]
        for entry in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            where !skipped.contains(entry.lastPathComponent) && (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            found += pubspecs(under: entry, depth: depth - 1)
        }
        return found
    }

    /// The mirrors' URLs and their refs: what is inside is replaced only when a mirror has new commits.
    static func signature(of mirrors: [(url: String, folder: URL)]) -> String {
        let text: String = mirrors.map { mirror -> String in
            let packed = (try? Data(contentsOf: mirror.folder.appending(path: "packed-refs"))) ?? Data()
            let date = (try? mirror.folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            return "\(mirror.url) \(packed.count) \(date)"
        }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
