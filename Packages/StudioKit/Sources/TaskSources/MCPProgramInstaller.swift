import CryptoKit
import Foundation
import Synchronization

/// An MCP server program from a GitHub repository whose releases hold `<command>-<tag>-<target>.tar.gz` archives
/// with their `.sha256`, and which `cargo install --git` can build.
public struct MCPProgram: Sendable, Hashable {
    public let repository: String
    public let command: String

    public init(repository: String, command: String) {
        self.repository = repository
        self.command = command
    }

    public static let atlassian = MCPProgram(repository: "rtmo0/mcp-atlassian", command: "atlassian-mcp")
    public static let kubernetes = MCPProgram(repository: "rtmo0/mcp-k8s", command: "k8s-mcp")

    /// Where it is installed: AI Studio's own folder first, then where cargo, Homebrew and pipx put programs.
    public func installed() -> URL? {
        let folders = [MCPProgramInstaller.folder.path(percentEncoded: false), "\(NSHomeDirectory())/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin"]
        return folders.map { URL(filePath: $0).appending(path: command) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }
}

/// Puts an MCP program into AI Studio's own folder: the release archive for this Mac from GitHub, checked against
/// its SHA-256, or, before there is a release, a build from source with the Rust toolchain on this Mac.
public enum MCPProgramInstaller {
    /// `~/Library/Application Support/AI Studio/bin`, where AI Studio also looks for MCP servers' programs.
    public static var folder: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/bin") }

    public enum Step: Sendable, Equatable {
        case downloading
        case building
    }

    /// Installs it unless it is there already; returns the program.
    public static func install(_ program: MCPProgram, transport: @escaping HTTPTransport = urlSessionTransport, progress: @Sendable (Step) async -> Void = { _ in }) async throws -> URL {
        if let found = program.installed() { return found }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appending(path: program.command)
        if let asset = try await latestAsset(of: program, transport: transport) {
            await progress(.downloading)
            try await download(asset, named: program.command, to: target, transport: transport)
            return target
        }
        guard let cargo = cargo() else {
            throw TaskSourceError("\(program.command) has no release for this Mac yet, and building it needs Rust: install it from rustup.rs, then try again.")
        }
        await progress(.building)
        try await build(program, with: cargo)
        guard FileManager.default.isExecutableFile(atPath: target.path(percentEncoded: false)) else {
            throw TaskSourceError("The build finished without \(program.command).")
        }
        return target
    }

    // MARK: The release

    struct Asset: Equatable {
        let archive: URL
        let checksum: URL?
    }

    /// `aarch64-apple-darwin` or `x86_64-apple-darwin`, as the release names its archives.
    static var target: String {
        #if arch(arm64)
        "aarch64-apple-darwin"
        #else
        "x86_64-apple-darwin"
        #endif
    }

    static func latestAsset(of program: MCPProgram, transport: @escaping HTTPTransport) async throws -> Asset? {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(program.repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        // 404: no release yet.
        guard response.statusCode == 200 else { return nil }
        return asset(in: try JSONSerialization.jsonObject(with: data), target: target)
    }

    static func asset(in release: Any, target: String) -> Asset? {
        let assets = ((release as? [String: Any])?["assets"] as? [[String: Any]]) ?? []
        func url(endingWith suffix: String) -> URL? {
            assets.first { ($0["name"] as? String)?.hasSuffix(suffix) == true }
                .flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:))
        }
        guard let archive = url(endingWith: "-\(target).tar.gz") else { return nil }
        return Asset(archive: archive, checksum: url(endingWith: "-\(target).tar.gz.sha256"))
    }

    /// The hex digest at the start of a `shasum -a 256` line.
    static func expectedDigest(_ line: String) -> String? {
        let digest = line.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
        return digest.flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) ? $0 : nil }
    }

    static func download(_ asset: Asset, named command: String, to target: URL, transport: @escaping HTTPTransport) async throws {
        let (archive, response) = try await transport(URLRequest(url: asset.archive))
        guard response.statusCode == 200 else { throw TaskSourceError("\(response.statusCode) downloading \(asset.archive.lastPathComponent).") }
        if let checksum = asset.checksum {
            let (line, _) = try await transport(URLRequest(url: checksum))
            let actual = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
            guard let expected = expectedDigest(String(decoding: line, as: UTF8.self)), expected == actual else {
                throw TaskSourceError("\(asset.archive.lastPathComponent) doesn’t match its SHA-256; nothing was installed.")
            }
        }
        let work = FileManager.default.temporaryDirectory.appending(path: "\(command)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let file = work.appending(path: "archive.tar.gz")
        try archive.write(to: file)
        try await run(URL(filePath: "/usr/bin/tar"), ["-xzf", file.path(percentEncoded: false), "-C", work.path(percentEncoded: false)], environment: [:])
        // The archive holds a folder named after itself with the program in it.
        guard let program = FileManager.default.enumerator(at: work, includingPropertiesForKeys: nil)?
            .compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == command }) else {
            throw TaskSourceError("\(asset.archive.lastPathComponent) has no \(command) in it.")
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: program, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path(percentEncoded: false))
    }

    // MARK: A build from source

    /// Cargo from rustup's stable toolchain, Homebrew or ~/.cargo.
    static func cargo() -> URL? {
        let home = NSHomeDirectory()
        let toolchains = URL(filePath: "\(home)/.rustup/toolchains")
        let stable = (try? FileManager.default.contentsOfDirectory(atPath: toolchains.path(percentEncoded: false)))?
            .filter { $0.hasPrefix("stable-") }.sorted().map { "\(home)/.rustup/toolchains/\($0)/bin/cargo" } ?? []
        return (stable + ["\(home)/.cargo/bin/cargo", "/opt/homebrew/bin/cargo", "/usr/local/bin/cargo"])
            .map { URL(filePath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }

    private static func build(_ program: MCPProgram, with cargo: URL) async throws {
        // rustc sits next to cargo; cmake and the C compiler come from Homebrew and the system.
        let path = [cargo.deletingLastPathComponent().path(percentEncoded: false), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        let root = folder.deletingLastPathComponent().path(percentEncoded: false)
        try await run(cargo, ["install", "--locked", "--git", "https://github.com/\(program.repository)", "--root", root], environment: ["PATH": path, "HOME": NSHomeDirectory()])
    }

    /// Runs a program to its end; its output is the error when it fails.
    private static func run(_ program: URL, _ arguments: [String], environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if !environment.isEmpty { process.environment = environment }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        // Read as it comes: a full pipe would stop a long build.
        let collected = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            collected.withLock { $0.append(chunk) }
        }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        output.fileHandleForReading.readabilityHandler = nil
        guard status == 0 else {
            let text = String(decoding: collected.withLock { $0 }, as: UTF8.self)
            throw TaskSourceError("\(program.lastPathComponent) failed: " + text.split(separator: "\n").suffix(6).joined(separator: "\n"))
        }
    }
}
