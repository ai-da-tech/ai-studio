import AgentKit
import CryptoKit
import Foundation
@testable import LocalInference
import Testing
import Updates

@Suite struct EngineInstallerTests {
    static func releaseJSON(tag: String = "v0.9.5", digest: String = "sha256:" + String(repeating: "ab", count: 32),
                            prerelease: Bool = false, name: String = "mistralrs-metal-aarch64-apple-darwin.tar.gz") -> Any {
        [
            "tag_name": tag, "draft": false, "prerelease": prerelease,
            "html_url": "https://github.com/EricLBuehler/mistral.rs/releases/tag/\(tag)",
            "assets": [
                ["name": "mistralrs-cuda130-sm90-x86_64-unknown-linux-gnu.tar.gz", "browser_download_url": "https://example.com/cuda.tar.gz",
                 "digest": "sha256:" + String(repeating: "cd", count: 32), "size": 900],
                ["name": name, "browser_download_url": "https://example.com/\(tag)/metal.tar.gz", "digest": digest, "size": 50_526_033]
            ]
        ] as [String: Any]
    }

    @Test func picksTheMetalBuildWithGitHubsDigest() throws {
        let release = try #require(EngineInstaller.release(in: Self.releaseJSON()))
        #expect(release.tag == "v0.9.5")
        #expect(release.archive.absoluteString == "https://example.com/v0.9.5/metal.tar.gz")
        #expect(release.sha256 == String(repeating: "ab", count: 32))
        #expect(release.size == 50_526_033)
    }

    @Test func noReleaseWithoutTheBuildOrItsDigest() {
        #expect(EngineInstaller.release(in: Self.releaseJSON(prerelease: true)) == nil)
        #expect(EngineInstaller.release(in: Self.releaseJSON(digest: "")) == nil)
        #expect(EngineInstaller.release(in: Self.releaseJSON(digest: "sha256:123")) == nil)
        #expect(EngineInstaller.release(in: Self.releaseJSON(name: "mistralrs-cpu-x86_64-apple-darwin.tar.gz")) == nil)
    }

    @Test func offersOnlyANewerRelease() throws {
        let release = try #require(EngineInstaller.release(in: Self.releaseJSON(tag: "v0.10.0")))
        let program = URL(filePath: "/tmp/mistralrs")
        #expect(EngineInstaller.isNewer(release, than: nil))
        let older = EngineInstaller.isNewer(release, than: EngineInstaller.Installed(tag: "v0.9.5", executable: program))
        #expect(older)
        let same = EngineInstaller.isNewer(release, than: .init(tag: "v0.10.0", executable: program))
        let later = EngineInstaller.isNewer(release, than: .init(tag: "v0.11.1", executable: program))
        #expect(same == false)
        #expect(later == false)
    }

    /// A release archive like mistral.rs's: the program alone at the top.
    static func archive(saying text: String) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appending(path: "engine-src-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \(text)\n".utf8).write(to: folder.appending(path: "mistralrs"))
        let file = folder.appending(path: "a.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", file.path(percentEncoded: false), "-C", folder.path(percentEncoded: false), "mistralrs"]
        try tar.run()
        tar.waitUntilExit()
        return try Data(contentsOf: file)
    }

    static func serving(_ data: Data) -> EngineTransport {
        { request in (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
    }

    @Test func installsCheckedAndKeepsOnlyTheCurrentVersion() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "engines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for (tag, text) in [("v0.9.4", "old"), ("v0.9.5", "new")] {
            let data = try Self.archive(saying: text)
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let release = EngineRelease(tag: tag, archive: URL(string: "https://example.com/\(tag).tar.gz")!, sha256: sha, size: data.count, page: nil)
            try await EngineInstaller.install(release, in: folder, transport: Self.serving(data))
        }
        let installed = try #require(EngineInstaller.installed(in: folder))
        #expect(installed.tag == "v0.9.5")
        #expect(try String(contentsOf: installed.executable, encoding: .utf8).contains("echo new"))
        let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
        #expect(entries == ["current", "v0.9.5"])
    }

    @Test func aDownloadThatDoesntMatchIsntInstalled() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "engines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try Self.archive(saying: "tampered")
        let release = EngineRelease(tag: "v0.9.5", archive: URL(string: "https://example.com/a.tar.gz")!,
                                    sha256: String(repeating: "0", count: 64), size: data.count, page: nil)
        await #expect(throws: UpdateError.self) { try await EngineInstaller.install(release, in: folder, transport: Self.serving(data)) }
        #expect(EngineInstaller.installed(in: folder) == nil)
    }
}

@Suite struct LocalEngineTests {
    @Test func servesOnTheLoopbackOnlyWithModelsInAIStudiosFolder() {
        let cache = URL(filePath: "/Users/me/Library/Application Support/AI Studio/models")
        let arguments = LocalEngine.arguments(for: EngineSettings(model: "Qwen/Qwen3-4B", quantization: "4", contextLength: 32768), port: 51234, cache: cache)
        #expect(arguments == ["serve", "--host", "127.0.0.1", "-p", "51234", "--no-ui", "--hf-cache", cache.path(percentEncoded: false),
                              "-m", "Qwen/Qwen3-4B", "--quant", "4", "--max-model-len", "32768"])
        let plain = LocalEngine.arguments(for: EngineSettings(model: "/models/mine", quantization: nil), port: 1, cache: cache)
        #expect(!plain.contains("--quant") && !plain.contains("--max-model-len"))
    }

    @Test func readsTheServedModelAndPlainLogLines() {
        #expect(LocalEngine.firstModel(in: Data(#"{"object":"list","data":[{"id":"Qwen/Qwen3-4B","object":"model"}]}"#.utf8)) == "Qwen/Qwen3-4B")
        #expect(LocalEngine.firstModel(in: Data(#"{"data":[]}"#.utf8)) == nil)
        #expect(LocalEngine.plain("\u{1B}[2m2026-12-05\u{1B}[0m \u{1B}[32m INFO\u{1B}[0m Loading model") == "2026-12-05  INFO Loading model")
    }

    @Test func findsAFreePortAndItsOwnMemory() throws {
        let port = try LocalEngine.freePort()
        #expect(port > 1024 && port < 65536)
        #expect((LocalEngine.footprint(of: getpid()) ?? 0) > 1_000_000)
    }
}

@Suite struct ModelCheckTests {
    /// Writes in pieces, and calls the tool when it has one.
    struct Scripted: ModelBackend {
        let callsTools: Bool
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
            AsyncThrowingStream { continuation in
                Task {
                    if request.tools.isEmpty {
                        for word in ["The ", "sea ", "is ", "wide."] {
                            try? await Task.sleep(for: .milliseconds(30))
                            continuation.yield(.text(word))
                        }
                        continuation.yield(.finished(ModelTurn(parts: [.text("The sea is wide.")], stopReason: .endTurn, usage: TokenUsage(input: 10, output: 8))))
                    } else if callsTools {
                        continuation.yield(.finished(ModelTurn(parts: [.toolCall(ToolCall(id: "1", name: "get_weather", arguments: .object(["city": .string("Paris")])))], stopReason: .toolUse)))
                    } else {
                        continuation.yield(.finished(ModelTurn(parts: [.text("It is sunny.")], stopReason: .endTurn)))
                    }
                    continuation.finish()
                }
            }
        }
    }

    @Test func measuresSpeedAndToolCalling() async throws {
        let good = try await ModelCheck.run(Scripted(callsTools: true), model: "m")
        #expect(good.callsTools)
        #expect(good.sample == "The sea is wide.")
        #expect((good.tokensPerSecond ?? 0) > 0)
        #expect(good.firstTextSeconds > 0)
        let talker = try await ModelCheck.run(Scripted(callsTools: false), model: "m")
        #expect(!talker.callsTools)
    }
}
