import CryptoKit
import Foundation
import Updates

/// Sends a request and returns the body and the response; replaced in tests.
public typealias EngineTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public let urlSessionEngineTransport: EngineTransport = { request in
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw EngineError("GitHub sent no HTTP answer.") }
    return (data, http)
}

public struct EngineError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A release of the inference engine that can be installed: its version and its archive for Apple silicon, with the
/// SHA-256 GitHub recorded when the archive was uploaded.
public struct EngineRelease: Sendable, Equatable {
    public let tag: String
    public let archive: URL
    public let sha256: String
    public let size: Int
    public let page: URL?

    public var version: AppVersion? { AppVersion(tag) }
}

/// The engine AI Studio runs models on this Mac with: mistral.rs, a Rust inference engine with Metal kernels for
/// Apple silicon, as the single binary its GitHub releases publish (it links only macOS's own frameworks). Nothing
/// is built in: AI Studio downloads the release, checks it against GitHub's SHA-256, keeps it in its own folder,
/// and offers a newer release when there is one.
public enum EngineInstaller {
    public static let repository = "EricLBuehler/mistral.rs"
    public static let command = "mistralrs"
    /// The Metal build; the only one for macOS.
    static let assetName = "mistralrs-metal-aarch64-apple-darwin.tar.gz"

    /// `~/Library/Application Support/AI Studio/engines/mistralrs`: a folder per version and `current` naming the
    /// one in use.
    public static var folder: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/engines/mistralrs") }

    /// The installed engine: its version and program.
    public struct Installed: Sendable, Equatable {
        public let tag: String
        public let executable: URL
    }

    public static func installed(in folder: URL = folder) -> Installed? {
        guard let tag = try? String(contentsOf: folder.appending(path: "current"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty else { return nil }
        let executable = folder.appending(path: tag).appending(path: command)
        guard FileManager.default.isExecutableFile(atPath: executable.path(percentEncoded: false)) else { return nil }
        return Installed(tag: tag, executable: executable)
    }

    /// The newest release with a build for this Mac; pre-releases and drafts aren't offered.
    public static func latest(transport: @escaping EngineTransport = urlSessionEngineTransport) async throws -> EngineRelease {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard response.statusCode == 200 else { throw EngineError("GitHub answered \(response.statusCode) for mistral.rs's releases.") }
        guard let release = release(in: try JSONSerialization.jsonObject(with: data)) else {
            throw EngineError("mistral.rs's latest release has no build for Apple silicon with its SHA-256.")
        }
        return release
    }

    /// The Metal archive of a release, as GitHub's API describes it; nil without it or its digest.
    static func release(in json: Any) -> EngineRelease? {
        guard let release = json as? [String: Any], let tag = release["tag_name"] as? String,
              release["draft"] as? Bool != true, release["prerelease"] as? Bool != true else { return nil }
        let assets = release["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == assetName }),
              let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
              let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else { return nil }
        let sha = String(digest.dropFirst("sha256:".count)).lowercased()
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return nil }
        return EngineRelease(tag: tag, archive: url, sha256: sha, size: asset["size"] as? Int ?? 0,
                             page: (release["html_url"] as? String).flatMap(URL.init(string:)))
    }

    /// Whether `release` is newer than what is installed.
    public static func isNewer(_ release: EngineRelease, than installed: Installed?) -> Bool {
        guard let installed else { return true }
        guard let new = release.version, let old = AppVersion(installed.tag) else { return release.tag != installed.tag }
        return old < new
    }

    /// Downloads the release, checks it, puts it beside the others and makes it current; older versions go.
    @discardableResult
    public static func install(_ release: EngineRelease, in folder: URL = folder,
                               transport: @escaping EngineTransport = urlSessionEngineTransport) async throws -> Installed {
        let (archive, response) = try await transport(URLRequest(url: release.archive))
        guard response.statusCode == 200 else { throw EngineError("\(response.statusCode) downloading \(release.archive.lastPathComponent).") }
        let actual = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard actual == release.sha256 else {
            throw EngineError("The mistral.rs \(release.tag) download doesn’t match its SHA-256; nothing was installed.")
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let work = folder.appending(path: ".part-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: work) }
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        let file = work.appending(path: "archive.tar.gz")
        try archive.write(to: file)
        try await untar(file, into: work)
        guard let program = fileManager.enumerator(at: work, includingPropertiesForKeys: nil)?
            .compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == command }) else {
            throw EngineError("\(release.archive.lastPathComponent) has no \(command) in it.")
        }
        let version = folder.appending(path: release.tag)
        try? fileManager.removeItem(at: version)
        try fileManager.createDirectory(at: version, withIntermediateDirectories: true)
        let executable = version.appending(path: command)
        try fileManager.moveItem(at: program, to: executable)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
        try Data(release.tag.utf8).write(to: folder.appending(path: "current"), options: .atomic)
        // Earlier versions aren't needed: one in use at a time.
        for entry in (try? fileManager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            where entry != release.tag && entry != "current" && !entry.hasPrefix(".") {
            try? fileManager.removeItem(at: folder.appending(path: entry))
        }
        return Installed(tag: release.tag, executable: executable)
    }

    /// Removes the engine; the models it downloaded stay.
    public static func uninstall(in folder: URL = folder) throws {
        try FileManager.default.removeItem(at: folder)
    }

    private static func untar(_ file: URL, into folder: URL) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = ["-xzf", file.path(percentEncoded: false), "-C", folder.path(percentEncoded: false)]
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status == 0 else { throw EngineError("The mistral.rs archive didn’t unpack (tar \(status)).") }
    }
}
