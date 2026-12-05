import BuiltinTools
import CryptoKit
import Foundation

/// A Go project's private modules for its sandbox or container. Go fetches modules matching `GOPRIVATE` straight
/// from their git servers with the user's credentials; inside there are none, and a company's GitLab may not even
/// be reachable, so the build fails. What Go already downloaded on this Mac — the modules' source, never the
/// credentials — goes in instead, as a file `GOPROXY` tried before the public one, and Go there is told those
/// modules aren't in the public checksum database.
public enum GoPrivateModules {
    /// Where the modules go inside, under the home folder.
    static let folder = ".cache/ai-studio/goproxy"

    /// What this Mac's Go has: its `GOPRIVATE` and the module download cache's folder for each pattern.
    public struct Local: Sendable, Equatable {
        public let patterns: [String]
        /// `<cache>/cache/download`, laid out as a module proxy.
        public let downloads: URL
        /// The folders under `downloads` with private modules, relative to it.
        public let folders: [String]
    }

    /// The private module patterns of `GOPRIVATE` (`gitlab.example.com/*,example.org/team`) as cache folders:
    /// the path up to the first wildcard, lowercase letters as Go escapes capitals (`!a`).
    static func cacheFolders(for goprivate: String) -> [String] {
        goprivate.split(separator: ",").compactMap { pattern -> String? in
            let parts = pattern.trimmingCharacters(in: .whitespaces).split(separator: "/")
            let fixed = parts.prefix { !$0.contains("*") && !$0.contains("?") && !$0.contains("[") }
            guard let host = fixed.first, host.contains(".") else { return nil }
            return fixed.map { part in
                part.map { $0.isUppercase ? "!" + $0.lowercased() : String($0) }.joined()
            }.joined(separator: "/")
        }
    }

    /// This Mac's private modules; nil without Go, `GOPRIVATE` or anything downloaded for it.
    public static func local() async -> Local? {
        guard let go = ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"].first(where: FileManager.default.isExecutableFile(atPath:)),
              let output = try? await ProcessRunner.run(go, ["env", "GOPRIVATE", "GOMODCACHE"], timeout: .seconds(20)), output.status == 0 else { return nil }
        let lines = output.output.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2, !lines[0].isEmpty, !lines[1].isEmpty else { return nil }
        let downloads = URL(filePath: lines[1]).appending(path: "cache/download")
        let folders = cacheFolders(for: lines[0]).filter {
            FileManager.default.fileExists(atPath: downloads.appending(path: $0).path(percentEncoded: false))
        }
        guard !folders.isEmpty else { return nil }
        return Local(patterns: lines[0].split(separator: ",").map(String.init), downloads: downloads, folders: folders)
    }

    /// The files under the private folders, sorted, and a digest of their names and sizes: what is inside is
    /// replaced only when this changes.
    static func signature(of local: Local) -> String {
        var entries: [String] = []
        for folder in local.folders {
            let root = local.downloads.appending(path: folder)
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey])
            while let url = enumerator?.nextObject() as? URL {
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
                entries.append("\(url.path(percentEncoded: false).dropFirst(local.downloads.path(percentEncoded: false).count)) \(size)")
            }
        }
        let text = (local.patterns + entries.sorted()).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The `go env -w` settings inside: the copied modules first, then the public proxy; the private ones kept
    /// out of the checksum database and not fetched from their servers.
    static func settings(proxy: String, patterns: [String]) -> String {
        let list = patterns.joined(separator: ",")
        return "go env -w GOPROXY=\(Shell.quote("file://\(proxy),https://proxy.golang.org,direct")) GONOSUMDB=\(Shell.quote(list)) GONOPROXY= GOPRIVATE="
    }

    /// Brings this Mac's private modules into `host` when it has Go and they changed since last time; returns
    /// whether anything was copied.
    @discardableResult
    public static func bring(to host: any ProjectHost) async -> Bool {
        guard let local = await local() else { return false }
        guard let home = try? await host.run("command -v go >/dev/null && printf %s \"$HOME\"", in: "/", timeout: .seconds(30)),
              home.status == 0, !home.output.isEmpty else { return false }
        let proxy = "\(home.output)/\(folder)"
        let marker = "\(proxy)/.signature"
        let signature = signature(of: local)
        if let data = try? await host.read(marker), String(decoding: data, as: UTF8.self) == signature { return false }
        // One archive of the private folders, unpacked inside.
        let archive = FileManager.default.temporaryDirectory.appending(path: "ai-studio-goproxy-\(UUID().uuidString.prefix(8)).tgz")
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let tar = try? await ProcessRunner.run("/usr/bin/tar", ["-czf", archive.path(percentEncoded: false), "-C", local.downloads.path(percentEncoded: false)] + local.folders,
                                                     environment: ["COPYFILE_DISABLE": "1"], timeout: .seconds(120)),
              tar.status == 0, let data = try? Data(contentsOf: archive) else { return false }
        let upload = "\(proxy).tgz"
        do {
            try await host.write(data, to: upload)
            let script = [
                "rm -rf \(Shell.quote(proxy))", "mkdir -p \(Shell.quote(proxy))",
                "tar -xzf \(Shell.quote(upload)) -C \(Shell.quote(proxy)) 2>/dev/null", "rm -f \(Shell.quote(upload))",
                settings(proxy: proxy, patterns: local.patterns),
            ].joined(separator: " && ")
            let result = try await host.run(script, in: "/", timeout: .seconds(120))
            guard result.status == 0 else { return false }
            try await host.write(Data(signature.utf8), to: marker)
            return true
        } catch {
            return false
        }
    }
}
