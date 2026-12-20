import CryptoKit
import Foundation
@testable import LocalInference
import Testing
import Updates

@Suite struct EngineArchiveTests {
    @Test func rejectsUntrustedArchives() async throws {
        let data = Data("release".utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = URL(string: "https://example.test/llama-b123-bin-macos-arm64.tar.gz")!
        let transport: UpdateTransport = { request in
            let address = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: address, statusCode: 200, httpVersion: nil, headerFields: nil))
            if address == url { return (data, response) }
            #expect(address.absoluteString == "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/b123")
            let asset = ["name": url.lastPathComponent, "browser_download_url": url.absoluteString, "digest": "sha256:" + hash]
            return (try JSONSerialization.data(withJSONObject: ["assets": [asset]]), response)
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try await EngineArchive.download(build: "b123", transport: transport)
        let file = folder.appending(path: EngineArchive.filename)
        try archive.bytes.write(to: file)
        let verified = try await EngineArchive.open(in: folder, build: "b123", transport: transport)
        try Data("changed".utf8).write(to: file)
        let (snapshot, _) = try await verified.localTransport(URLRequest(url: url))
        #expect(snapshot == data)
        await #expect(throws: CocoaError.self) { try await EngineArchive.open(in: folder, build: "b123", transport: transport) }
        await #expect(throws: CocoaError.self) { try await EngineArchive.download(build: "../bad", transport: transport) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder)
        #expect(!EngineArchive.available(in: folder))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ENGINE_ARCHIVE_LIVE"] == "1"))
    func installsArchivedEngineInTemporaryFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appending(path: "sample.gguf")
        try Data("sample".utf8).write(to: model)
        let settings = EngineSettings(model: model.path)
        let build = try #require(LlamaInstaller.installed()).tag
        var profile = CheckedProfile(settings: settings, idleMinutes: 0, sampling: Sampling(), build: build, callsTools: true)
        profile.files = try await ProfileFiles.capture(settings)
        let archive = try await EngineArchive.download(build: build)
        let saved = try await profile.backup(in: root, engine: archive)
        let folder = URL(filePath: saved.settings.model).deletingLastPathComponent()
        let restored = try await CheckedProfile.openBackup(in: folder)
        let verified = try await EngineArchive.open(in: folder, build: restored.build)
        let tool = LlamaInstaller.tool(in: root.appending(path: "engine"))
        let installed = try await tool.install(verified.release, verifyAndKeepPrevious: true, transport: verified.localTransport)
        #expect(installed.tag == build)
        #expect(tool.installed() == installed)
    }
}
