import CryptoKit
import Foundation
import Security
import Synchronization

public typealias UpdateTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public let urlSessionUpdateTransport: UpdateTransport = { request in
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw UpdateError("GitHub sent no HTTP answer.") }
    return (data, http)
}

/// Fetches a request, telling how many bytes came of how many (nil when the server doesn't say).
public typealias UpdateProgressTransport = @Sendable (URLRequest, @escaping @Sendable (_ received: Int64, _ total: Int64?) -> Void)
    async throws -> (Data, HTTPURLResponse)

/// A download through URLSession that reports its progress as it goes.
public let urlSessionProgressTransport: UpdateProgressTransport = { request, progress in
    let watcher = DownloadWatcher(progress: progress)
    let session = URLSession(configuration: .default, delegate: watcher, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    return try await withCheckedThrowingContinuation { continuation in
        watcher.start(continuation)
        session.downloadTask(with: request).resume()
    }
}

/// Where an update is: the archive coming, then the checks before anything is replaced.
public enum UpdateStep: Sendable, Equatable {
    case downloading(received: Int64, total: Int64?)
    case checkingChecksum
    case unpacking
    case checkingSignature
    /// Checked: the app quits — after stopping what it runs, when it does — and the new one opens in its place.
    case restarting
}

private final class DownloadWatcher: NSObject, URLSessionDownloadDelegate, Sendable {
    private let progress: @Sendable (Int64, Int64?) -> Void
    private let finish = Mutex<CheckedContinuation<(Data, HTTPURLResponse), any Error>?>(nil)

    init(progress: @escaping @Sendable (Int64, Int64?) -> Void) { self.progress = progress }

    func start(_ continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>) { finish.withLock { $0 = continuation } }

    private func end(_ result: Result<(Data, HTTPURLResponse), any Error>) {
        finish.withLock { continuation in
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone once this returns: read now.
        guard let http = downloadTask.response as? HTTPURLResponse else { return end(.failure(UpdateError("GitHub sent no HTTP answer."))) }
        do {
            end(.success((try Data(contentsOf: location), http)))
        } catch {
            end(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { end(.failure(error)) }
    }
}

public struct UpdateError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A version such as 0.2.0 or v1.10, compared part by part as numbers.
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    public let parts: [Int]

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces).drop { $0 == "v" || $0 == "V" }
        // A pre-release's suffix (0.2.0-beta) isn't compared; such tags aren't offered (see `latest`).
        let core = trimmed.split(separator: "-").first ?? ""
        let parts = core.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        self.parts = parts.compactMap { $0 }
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        for index in 0..<max(lhs.parts.count, rhs.parts.count) {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool { !(lhs < rhs) && !(rhs < lhs) }

    public var description: String { parts.map(String.init).joined(separator: ".") }
}

/// A release of AI Studio that can be installed: its version, notes, and the app's archive with its checksum.
public struct AppRelease: Sendable, Equatable {
    public let version: AppVersion
    public let tag: String
    public let notes: String
    public let page: URL?
    /// The archive's API url, which a private repository's token can download.
    public let archive: URL
    public let checksum: URL

    /// `AIStudio-<version>.zip` and `AIStudio-<version>.zip.sha256`, as scripts/release.sh makes them; the editor's
    /// are `AIStudioCode-<version>.zip` in the same release.
    public static func archiveName(_ version: AppVersion, product: String = "AIStudio") -> String { "\(product)-\(version).zip" }
}

/// Finds and installs newer releases of AI Studio from a GitHub repository.
public struct AppUpdater: Sendable {
    public let repository: String
    /// Which app's archive a release is read for: `AIStudio`, or `AIStudioCode` for the editor.
    public let product: String
    let token: String?
    let transport: UpdateTransport
    let api: URL

    public init(repository: String = "ai-da-tech/ai-studio", product: String = "AIStudio", token: String?, transport: @escaping UpdateTransport = urlSessionUpdateTransport,
                api: URL = URL(string: "https://api.github.com")!) {
        self.repository = repository
        self.product = product
        self.token = token.flatMap { $0.isEmpty ? nil : $0 }
        self.transport = transport
        self.api = api
    }

    private func request(_ url: URL, accept: String = "application/vnd.github+json") -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// The newest published release with an archive, when it is newer than `current`; nil when AI Studio is up to date.
    public func newer(than current: AppVersion) async throws -> AppRelease? {
        let (data, response) = try await transport(request(api.appending(path: "repos/\(repository)/releases/latest")))
        switch response.statusCode {
        case 200: break
        case 404:
            throw UpdateError(token == nil
                ? "No releases found. A private repository needs a GitHub token in Settings → GitHub."
                : "No releases found in \(repository).")
        case 401, 403: throw UpdateError("GitHub refused the token in Settings → GitHub.")
        default: throw UpdateError("GitHub answered \(response.statusCode).")
        }
        guard let release = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UpdateError("GitHub sent something other than a release.") }
        return try Self.release(from: release, product: product).flatMap { $0.version > current ? $0 : nil }
    }

    static func release(from json: [String: Any], product: String = "AIStudio") throws -> AppRelease? {
        guard json["draft"] as? Bool != true, json["prerelease"] as? Bool != true,
              let tag = json["tag_name"] as? String, let version = AppVersion(tag) else { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        func asset(_ name: String) -> URL? {
            (assets.first { $0["name"] as? String == name }?["url"] as? String).flatMap(URL.init(string:))
        }
        let name = AppRelease.archiveName(version, product: product)
        guard let archive = asset(name), let checksum = asset(name + ".sha256") else {
            throw UpdateError("Release \(tag) has no \(name) with its .sha256.")
        }
        return AppRelease(version: version, tag: tag, notes: json["body"] as? String ?? "",
                          page: (json["html_url"] as? String).flatMap(URL.init(string:)), archive: archive, checksum: checksum)
    }

    /// Downloads the release, checks its archive against its SHA-256, unpacks it and checks that the app in it is
    /// signed as `installed` is (the same certificate). Returns the new app, in a folder of its own.
    /// `fetch`, when given, brings the archive with its progress; `step` hears where the update is.
    public func download(_ release: AppRelease, matching installed: URL, fetch: UpdateProgressTransport? = nil,
                         step: @escaping @Sendable (UpdateStep) -> Void = { _ in }) async throws -> URL {
        let (sums, sumsAnswer) = try await transport(request(release.checksum, accept: "application/octet-stream"))
        guard sumsAnswer.statusCode == 200, let expected = String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isWhitespace).first.map(String.init),
              expected.count == 64 else { throw UpdateError("The release’s checksum couldn’t be read.") }
        step(.downloading(received: 0, total: nil))
        let archiveRequest = request(release.archive, accept: "application/octet-stream")
        let (archive, archiveAnswer) = if let fetch {
            try await fetch(archiveRequest) { step(.downloading(received: $0, total: $1)) }
        } else {
            try await transport(archiveRequest)
        }
        guard archiveAnswer.statusCode == 200 else { throw UpdateError("The download failed (\(archiveAnswer.statusCode)).") }
        step(.checkingChecksum)
        guard Self.sha256(archive) == expected.lowercased() else { throw UpdateError("The download doesn’t match the release’s checksum; nothing was installed.") }

        let folder = FileManager.default.temporaryDirectory.appending(path: "ai-studio-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var handedOff = false
        defer { if !handedOff { try? FileManager.default.removeItem(at: folder) } }
        let zip = folder.appending(path: AppRelease.archiveName(release.version, product: product))
        try archive.write(to: zip)
        step(.unpacking)
        try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path(percentEncoded: false), folder.appending(path: "app").path(percentEncoded: false)])
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder.appending(path: "app"), includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" }) else { throw UpdateError("The archive holds no app.") }
        step(.checkingSignature)
        try Self.verify(app, signedLike: installed)
        try FileManager.default.removeItem(at: zip)
        handedOff = true
        return app
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The new app's signature is valid and meets the installed app's designated requirement: the same
    /// certificate, so a download that someone else built and signed is refused.
    public static func verify(_ app: URL, signedLike installed: URL) throws {
        var installedCode: SecStaticCode?
        var newCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(installed as CFURL, [], &installedCode) == errSecSuccess, let installedCode,
              SecStaticCodeCreateWithPath(app as CFURL, [], &newCode) == errSecSuccess, let newCode else {
            throw UpdateError("The apps’ signatures couldn’t be read.")
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(installedCode, [], &requirement) == errSecSuccess, let requirement else {
            throw UpdateError("This copy of AI Studio isn’t signed, so an update can’t be checked against it.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(newCode, flags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError("The update isn’t signed like this copy of AI Studio (\(status)); nothing was installed.")
        }
    }

    /// Only remove the workspace created by download, never a caller's arbitrary parent directory.
    static func discardDownload(_ app: URL) {
        let contents = app.deletingLastPathComponent()
        let root = contents.deletingLastPathComponent()
        guard contents.lastPathComponent == "app",
              root.lastPathComponent.hasPrefix("ai-studio-update-"),
              UUID(uuidString: String(root.lastPathComponent.dropFirst("ai-studio-update-".count))) != nil,
              root.deletingLastPathComponent().standardizedFileURL.path == FileManager.default.temporaryDirectory.standardizedFileURL.path
        else { return }
        try? FileManager.default.removeItem(at: root)
    }

    /// Stage beside the destination so both moves (including rollback) stay on one volume.
    @discardableResult
    public static func install(_ app: URL, replacing installed: URL, after pid: Int32, reopen: Bool = true,
                               failureMessage: String = "The update failed.") throws -> Process {
        defer { discardDownload(app) }
        try checkReplaceable(installed)
        let stage = installed.deletingLastPathComponent().appending(path: ".studio-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var started = false
        defer { if !started { try? FileManager.default.removeItem(at: stage) } }
        let next = stage.appending(path: "next.app")
        try FileManager.default.copyItem(at: app, to: next)
        try verify(next, signedLike: installed)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", swapScript, "studio-update", installed.path, stage.path, String(pid),
                             reopen ? "yes" : "no", failureMessage]
        try process.run()
        started = true
        return process
    }

    static let swapScript = """
    target=$1
    stage=$2
    old="$stage/previous.app"
    failed() {
        if [ "$4" = yes ]; then
            /usr/bin/osascript -e 'on run argv' -e 'display alert (item 1 of argv) as critical' -e 'end run' "$5"
            if [ -d "$target" ]; then /usr/bin/open "$target"; else /usr/bin/open "$stage"; fi
        fi
        exit 1
    }
    while kill -0 "$3" 2>/dev/null; do sleep 0.2; done
    if ! /bin/mv "$target" "$old"; then
        /bin/rm -rf "$stage/next.app"
        /bin/rmdir "$stage"
        failed "$@"
    fi
    if ! /bin/mv "$stage/next.app" "$target"; then
        if /bin/mv "$old" "$target"; then /bin/rm -rf "$stage"; fi
        failed "$@"
    fi
    /usr/bin/xattr -dr com.apple.quarantine "$target" 2>/dev/null
    if [ "$4" = yes ] && ! /usr/bin/open "$target"; then
        /bin/mv "$target" "$stage/next.app" && /bin/mv "$old" "$target" && /bin/rm -rf "$stage"
        failed "$@"
    fi
    /bin/rm -rf "$stage"
    """

    /// The installed app can be swapped where it is: not run from macOS's read-only copy of a downloaded app
    /// (App Translocation), and in a folder the user can write to. Checked before AI Studio quits.
    public static func checkReplaceable(_ installed: URL) throws {
        let path = installed.path(percentEncoded: false)
        if path.contains("/AppTranslocation/") {
            throw UpdateError("AI Studio runs from a temporary copy macOS made. Move it to Applications, open it from there, then update.")
        }
        guard FileManager.default.isWritableFile(atPath: installed.deletingLastPathComponent().path(percentEncoded: false)) else {
            throw UpdateError("AI Studio can’t replace itself in \(installed.deletingLastPathComponent().path(percentEncoded: false)); move it to a folder you can write to.")
        }
    }

    static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: diagnostics, as: UTF8.self)
            throw UpdateError("\(URL(filePath: tool).lastPathComponent) failed: \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
