import CryptoKit
import Foundation

/// A program AI Studio uses but doesn't carry: the build for this Mac from its project's GitHub releases, checked
/// against the SHA-256 GitHub records for the file, kept in AI Studio's folder a version at a time, and offered
/// again when a newer release is out. llama.cpp and PlantUML come this way.
public struct ReleaseTool: Sendable {
    public let repository: String
    /// The program's name in the archive and in its folder.
    public let command: String
    /// The archive for Apple silicon among a release's files, by name and tag (`v1.2026.10`).
    public let assetName: @Sendable (_ tag: String) -> String
    /// `~/Library/Application Support/AI Studio/<folder>`: a folder per version and `current` naming the one in use.
    public let folder: URL
    /// Where the program is in its archive when the tool needs all of it (Lima: `bin/limactl` beside `share/` and
    /// `libexec/`); nil when the program alone is kept.
    public let treeExecutable: String?
    /// Where the newest release is read when it isn't GitHub's (MongoDB's tools have a feed of their own).
    public let feed: (@Sendable (_ transport: @escaping UpdateTransport) async throws -> Release)?

    public init(repository: String, command: String, folder: String, treeExecutable: String? = nil,
                feed: (@Sendable (_ transport: @escaping UpdateTransport) async throws -> Release)? = nil,
                assetName: @escaping @Sendable (_ tag: String) -> String) {
        self.init(repository: repository, command: command, folder: URL.applicationSupportDirectory.appending(path: "AI Studio/\(folder)"),
                  treeExecutable: treeExecutable, feed: feed, assetName: assetName)
    }

    public init(repository: String, command: String, folder: URL, treeExecutable: String? = nil,
                feed: (@Sendable (_ transport: @escaping UpdateTransport) async throws -> Release)? = nil,
                assetName: @escaping @Sendable (_ tag: String) -> String) {
        self.repository = repository
        self.command = command
        self.assetName = assetName
        self.folder = folder
        self.treeExecutable = treeExecutable
        self.feed = feed
    }

    /// The program within a version's folder.
    func executable(in version: URL) -> URL {
        version.appending(path: treeExecutable ?? command)
    }

    /// A release with a build for this Mac.
    public struct Release: Sendable, Equatable {
        public let tag: String
        public let archive: URL
        public let sha256: String
        public let size: Int
        public let page: URL?

        public init(tag: String, archive: URL, sha256: String, size: Int, page: URL?) {
            self.tag = tag
            self.archive = archive
            self.sha256 = sha256
            self.size = size
            self.page = page
        }

        public var version: AppVersion? { AppVersion(tag) }
    }

    /// The installed program and its version.
    public struct Installed: Sendable, Equatable {
        public let tag: String
        public let executable: URL

        public init(tag: String, executable: URL) {
            self.tag = tag
            self.executable = executable
        }
    }

    private func version(named marker: String) -> Installed? {
        guard let tag = try? String(contentsOf: folder.appending(path: marker), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              Self.safeTag(tag) else { return nil }
        let executable = executable(in: folder.appending(path: tag))
        guard FileManager.default.isExecutableFile(atPath: executable.path(percentEncoded: false)) else { return nil }
        return Installed(tag: tag, executable: executable)
    }

    private static func safeTag(_ tag: String) -> Bool {
        tag.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._+-]*/) != nil && tag.lowercased() != "current"
    }

    public func installed() -> Installed? { version(named: "current") }

    public func previous() -> Installed? {
        guard let candidate = version(named: ".previous"), candidate != installed() else { return nil }
        return candidate
    }

    public func restore(_ expected: Installed) throws {
        guard previous() == expected else { throw CocoaError(.fileNoSuchFile) }
        try Data(expected.tag.utf8).write(to: folder.appending(path: "current"), options: .atomic)
        try? FileManager.default.removeItem(at: folder.appending(path: ".previous"))
    }

    /// The newest release with a build for this Mac; pre-releases and drafts aren't offered.
    public func latest(transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> Release {
        if let feed { return try await feed(transport) }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard response.statusCode == 200 else { throw UpdateError("GitHub answered \(response.statusCode) for \(repository)’s releases.") }
        guard let release = release(in: try JSONSerialization.jsonObject(with: data)) else {
            throw UpdateError("\(repository)’s latest release has no build for Apple silicon with its SHA-256.")
        }
        return release
    }

    /// This Mac's archive in a release as GitHub's API describes it; nil without it or its digest.
    public func release(in json: Any) -> Release? {
        guard let release = json as? [String: Any], let tag = release["tag_name"] as? String,
              release["draft"] as? Bool != true, release["prerelease"] as? Bool != true else { return nil }
        let name = assetName(tag)
        let assets = release["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == name }),
              let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
              let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else { return nil }
        let sha = String(digest.dropFirst("sha256:".count)).lowercased()
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return nil }
        return Release(tag: tag, archive: url, sha256: sha, size: asset["size"] as? Int ?? 0,
                       page: (release["html_url"] as? String).flatMap(URL.init(string:)))
    }

    /// Whether `release` is newer than what is installed.
    public func isNewer(_ release: Release, than installed: Installed?) -> Bool {
        guard let installed else { return true }
        guard let new = release.version, let old = AppVersion(installed.tag) else { return release.tag != installed.tag }
        return old < new
    }

    /// Downloads the release, checks it, unpacks it beside the others and makes it current; optionally retains the last engine after probing the new build.
    @discardableResult
    public func install(_ release: Release, verifyAndKeepPrevious: Bool = false, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> Installed {
        guard Self.safeTag(release.tag) else { throw CocoaError(.fileWriteInvalidFileName) }
        let prior = installed()
        if verifyAndKeepPrevious, let prior, prior.tag == release.tag { return prior }
        let (archive, response) = try await transport(URLRequest(url: release.archive))
        guard response.statusCode == 200 else { throw UpdateError("\(response.statusCode) downloading \(release.archive.lastPathComponent).") }
        let actual = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard actual == release.sha256 else {
            throw UpdateError("The \(command) \(release.tag) download doesn’t match its SHA-256; nothing was installed.")
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let work = folder.appending(path: ".part-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: work) }
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        let name = release.archive.lastPathComponent
        let isZip = name.hasSuffix(".zip")
        let isTar = [".tar.gz", ".tgz", ".tar.bz2", ".tbz", ".tar.xz", ".txz"].contains { name.hasSuffix($0) }
        // A program released as itself, not in an archive (docker compose, buildx, clickhouse).
        let file = work.appending(path: isZip ? "archive.zip" : isTar ? "archive.tar" : command)
        try archive.write(to: file)
        if !isZip && !isTar {
        } else if isZip {
            try await Self.run("/usr/bin/ditto", ["-x", "-k", file.path(percentEncoded: false), work.path(percentEncoded: false)])
        } else {
            // bsdtar tells gzip, bzip2 and xz apart itself.
            try await Self.run("/usr/bin/tar", ["-xf", file.path(percentEncoded: false), "-C", work.path(percentEncoded: false)])
        }
        let version = folder.appending(path: release.tag)
        try? fileManager.removeItem(at: version)
        let executable = executable(in: version)
        if let treeExecutable {
            // The whole tree, as the archive has it; or what is inside its one folder (mongosh-2.14.3-darwin-arm64/).
            try fileManager.removeItem(at: file)
            var tree = work
            let entries = (try? fileManager.contentsOfDirectory(atPath: work.path(percentEncoded: false)))?.filter { !$0.hasPrefix(".") } ?? []
            if !fileManager.isExecutableFile(atPath: work.appending(path: treeExecutable).path(percentEncoded: false)), entries.count == 1 {
                tree = work.appending(path: entries[0])
            }
            guard fileManager.isExecutableFile(atPath: tree.appending(path: treeExecutable).path(percentEncoded: false)) else {
                throw UpdateError("\(release.archive.lastPathComponent) has no \(treeExecutable) in it.")
            }
            try fileManager.moveItem(at: tree, to: version)
        } else {
            guard let program = fileManager.enumerator(at: work, includingPropertiesForKeys: nil)?
                .compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == command }) else {
                throw UpdateError("\(release.archive.lastPathComponent) has no \(command) in it.")
            }
            try fileManager.createDirectory(at: version, withIntermediateDirectories: true)
            try fileManager.moveItem(at: program, to: executable)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
        }
        if verifyAndKeepPrevious {
            do {
                try await Self.run(executable.path(percentEncoded: false), ["--version"])
                try Task.checkCancellation()
                if let prior {
                    try Data(prior.tag.utf8).write(to: folder.appending(path: ".previous"), options: .atomic)
                }
            } catch {
                try? fileManager.removeItem(at: version)
                throw error
            }
        }
        try Data(release.tag.utf8).write(to: folder.appending(path: "current"), options: .atomic)
        let retained = verifyAndKeepPrevious ? prior?.tag : nil
        for entry in (try? fileManager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            where entry != retained && entry != release.tag && entry != "current" && !entry.hasPrefix(".") {
            try? fileManager.removeItem(at: folder.appending(path: entry))
        }
        return Installed(tag: release.tag, executable: executable)
    }

    /// Removes the program and its versions.
    public func uninstall() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private static func run(_ program: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        if status != 0, arguments == ["--version"] { throw CocoaError(.executableLoad) }
        guard status == 0 else { throw UpdateError("The archive didn’t unpack (\((program as NSString).lastPathComponent) \(status)).") }
    }
}
