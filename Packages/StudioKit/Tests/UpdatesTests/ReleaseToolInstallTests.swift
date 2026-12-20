import CryptoKit
import Foundation
import Testing
@testable import Updates

@Suite struct ReleaseToolInstallTests {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "release-tool-\(UUID().uuidString.prefix(8))")
    }

    static func release(_ data: Data, name: String) -> ReleaseTool.Release {
        ReleaseTool.Release(tag: "v2.3.0", archive: URL(string: "https://example.com/\(name)")!,
                            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), size: data.count, page: nil)
    }

    static func serving(_ data: Data) -> UpdateTransport {
        { request in (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
    }

    @Test func aToolThatNeedsItsWholeTreeKeepsIt() async throws {
        let source = Self.folder()
        defer { try? FileManager.default.removeItem(at: source) }
        try FileManager.default.createDirectory(at: source.appending(path: "bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appending(path: "share/lima"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho lima\n".utf8).write(to: source.appending(path: "bin/limactl"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.appending(path: "bin/limactl").path(percentEncoded: false))
        try Data("agent".utf8).write(to: source.appending(path: "share/lima/agent.gz"))
        let archive = source.appending(path: "lima.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path(percentEncoded: false), "-C", source.path(percentEncoded: false), "./bin", "./share"]
        try tar.run()
        tar.waitUntilExit()
        let data = try Data(contentsOf: archive)

        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = ReleaseTool(repository: "lima-vm/lima", command: "limactl", folder: folder, treeExecutable: "bin/limactl") { _ in "lima.tar.gz" }
        let installed = try await tool.install(Self.release(data, name: "lima-2.3.0-Darwin-arm64.tar.gz"), transport: Self.serving(data))
        #expect(installed.executable.path(percentEncoded: false).hasSuffix("v2.3.0/bin/limactl"))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "v2.3.0/share/lima/agent.gz").path(percentEncoded: false)))
        #expect(tool.installed() == installed)
    }

    @Test func aProgramReleasedAsItselfIsKeptAsIs() async throws {
        let data = Data("#!/bin/sh\necho compose\n".utf8)
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = ReleaseTool(repository: "docker/compose", command: "docker-compose", folder: folder) { _ in "docker-compose-darwin-aarch64" }
        let installed = try await tool.install(Self.release(data, name: "docker-compose-darwin-aarch64"), transport: Self.serving(data))
        #expect(try Data(contentsOf: installed.executable) == data)
        #expect(FileManager.default.isExecutableFile(atPath: installed.executable.path(percentEncoded: false)))
    }

    @Test func engineProbeAndRestore() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = ReleaseTool(repository: "test/engine", command: "engine", folder: folder) { _ in "engine" }
        func install(_ tag: String, status: Int) async throws -> ReleaseTool.Installed {
            let bytes = Data("#!/bin/sh\nexit \(status)\n".utf8)
            let sample = Self.release(bytes, name: "engine")
            let release = ReleaseTool.Release(tag: tag, archive: sample.archive, sha256: sample.sha256, size: bytes.count, page: nil)
            return try await tool.install(release, verifyAndKeepPrevious: true, transport: Self.serving(bytes))
        }
        let first = try await install("b1", status: 0)
        let second = try await install("b2", status: 0)
        #expect(tool.previous() == first)
        await #expect(throws: CocoaError.self) { try await install("b3", status: 1) }
        #expect(tool.installed() == second)
        #expect(tool.previous() == first)
        try tool.restore(first)
        #expect(tool.installed() == first)
        #expect(tool.previous() == nil)
        #expect(throws: CocoaError.self) { try tool.restore(second) }
    }
}
