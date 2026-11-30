import CryptoKit
import Foundation
import Testing
@testable import TaskSources

struct MCPProgramInstallerTests {
    @Test func picksThisMacsArchiveAndItsChecksum() {
        let release: [String: Any] = ["assets": [
            ["name": "atlassian-mcp-v0.2.0-x86_64-unknown-linux-gnu.tar.gz", "browser_download_url": "https://x/linux.tar.gz"],
            ["name": "atlassian-mcp-v0.2.0-aarch64-apple-darwin.tar.gz", "browser_download_url": "https://x/arm.tar.gz"],
            ["name": "atlassian-mcp-v0.2.0-aarch64-apple-darwin.tar.gz.sha256", "browser_download_url": "https://x/arm.tar.gz.sha256"],
        ]]
        #expect(MCPProgramInstaller.asset(in: release, target: "aarch64-apple-darwin")
                == .init(archive: URL(string: "https://x/arm.tar.gz")!, checksum: URL(string: "https://x/arm.tar.gz.sha256")!))
        #expect(MCPProgramInstaller.asset(in: release, target: "x86_64-apple-darwin") == nil)
        #expect(MCPProgramInstaller.asset(in: [String: Any](), target: "aarch64-apple-darwin") == nil)
    }

    @Test func readsShasumLines() {
        let digest = String(repeating: "ab", count: 32)
        #expect(MCPProgramInstaller.expectedDigest("\(digest)  atlassian-mcp.tar.gz\n") == digest)
        #expect(MCPProgramInstaller.expectedDigest("not a digest") == nil)
    }

    /// A real archive, laid out as the release makes it, unpacked into place; a wrong checksum installs nothing.
    @Test func installsTheProgramFromACheckedArchive() async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "installer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let inner = work.appending(path: "atlassian-mcp-v0.2.0-aarch64-apple-darwin")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho 0.2.0\n".utf8).write(to: inner.appending(path: "atlassian-mcp"))
        try Data("readme".utf8).write(to: inner.appending(path: "README.md"))
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", work.appending(path: "a.tar.gz").path(percentEncoded: false), "-C", work.path(percentEncoded: false), inner.lastPathComponent]
        try tar.run()
        tar.waitUntilExit()
        let archive = try Data(contentsOf: work.appending(path: "a.tar.gz"))
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let asset = MCPProgramInstaller.Asset(archive: URL(string: "https://x/a.tar.gz")!, checksum: URL(string: "https://x/a.tar.gz.sha256")!)

        func transport(checksum: String) -> HTTPTransport {
            { request in
                let body = request.url!.lastPathComponent.hasSuffix(".sha256") ? Data("\(checksum)  a.tar.gz\n".utf8) : archive
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let target = work.appending(path: "bin-atlassian-mcp")
        await #expect(throws: TaskSourceError.self) {
            try await MCPProgramInstaller.download(asset, named: "atlassian-mcp", to: target, transport: transport(checksum: String(repeating: "0", count: 64)))
        }
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))

        try await MCPProgramInstaller.download(asset, named: "atlassian-mcp", to: target, transport: transport(checksum: digest))
        #expect(FileManager.default.isExecutableFile(atPath: target.path(percentEncoded: false)))
        #expect(try String(contentsOf: target, encoding: .utf8).contains("0.2.0"))
    }
}

/// The real GitHub release of a program (`STUDIO_RELEASE_LIVE=atlassian` or `kubernetes`): found for this Mac,
/// downloaded, checked against its SHA-256, unpacked and run.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_RELEASE_LIVE"] != nil))
struct LiveReleaseTests {
    @Test func installsFromTheRealRelease() async throws {
        let program: MCPProgram = ProcessInfo.processInfo.environment["STUDIO_RELEASE_LIVE"] == "kubernetes" ? .kubernetes : .atlassian
        let asset = try #require(try await MCPProgramInstaller.latestAsset(of: program, transport: urlSessionTransport))
        #expect(asset.checksum != nil)
        let target = FileManager.default.temporaryDirectory.appending(path: "\(program.command)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        try await MCPProgramInstaller.download(asset, named: program.command, to: target, transport: urlSessionTransport)
        let process = Process()
        process.executableURL = target
        process.arguments = ["--version"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let version = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(version.contains("0.1.0"), "\(version)")
        print("\(asset.archive.lastPathComponent): \(version)")
    }
}
