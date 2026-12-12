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
                              "-m", "Qwen/Qwen3-4B", "--quant", "4"])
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

@Suite struct LlamaInstallerTests {
    static func build(_ tag: String, digest: String = "sha256:" + String(repeating: "cd", count: 32)) -> [String: Any] {
        ["tag_name": tag, "prerelease": true, "html_url": "https://github.com/ggml-org/llama.cpp/releases/tag/\(tag)",
         "assets": [["name": "llama-\(tag)-bin-macos-x64.tar.gz", "browser_download_url": "https://example.invalid/x64", "digest": digest],
                    ["name": "llama-\(tag)-bin-macos-arm64.tar.gz", "browser_download_url": "https://example.invalid/arm64",
                     "digest": digest, "size": 17_066_377]]]
    }

    @Test func theStableReleaseNamesItsBuild() async throws {
        let stable = try JSONSerialization.data(withJSONObject: ["tag_name": "v1.1.1", "prerelease": false,
                                     "assets": [["name": "nightly-tag.txt", "browser_download_url": "https://example.invalid/nightly-tag.txt"]]] as [String: Any])
        let build = try JSONSerialization.data(withJSONObject: Self.build("b12977"))
        let transport: UpdateTransport = { request in
            let url = request.url!.absoluteString
            let body: Data = if url.hasSuffix("/releases/latest") { stable }
                else if url.hasSuffix("nightly-tag.txt") { Data("b12977\n".utf8) }
                else if url.hasSuffix("/releases/tags/b12977") { build }
                else { Data() }
            return (body, HTTPURLResponse(url: request.url!, statusCode: body.isEmpty ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
        let release = try await LlamaInstaller.tool().latest(transport: transport)
        #expect(release.tag == "b12977")
        #expect(release.archive.absoluteString == "https://example.invalid/arm64")
        #expect(release.sha256 == String(repeating: "cd", count: 32))
    }

    @Test func noBuildWithoutItsDigest() {
        #expect(LlamaInstaller.release(in: Self.build("b1", digest: "md5:00"), tag: "b1") == nil)
        #expect(LlamaInstaller.isBuildTag("b12977") && !LlamaInstaller.isBuildTag("v1.1.1"))
    }

    @Test func servesAGGUFOnTheLoopbackWithOneSlot() {
        let fromHub = LocalEngine.llamaArguments(for: EngineSettings(model: "ggml-org/gpt-oss-20b-GGUF", quantization: nil), port: 5000)
        #expect(fromHub.starts(with: ["--host", "127.0.0.1", "--port", "5000", "--no-ui", "-np", "1", "-c", "32768"]))
        #expect(fromHub.suffix(2) == ["-hf", "ggml-org/gpt-oss-20b-GGUF"])
        let file = LocalEngine.llamaArguments(for: EngineSettings(model: "/models/a.gguf", quantization: nil, contextLength: 16384), port: 5000)
        #expect(file.contains("16384") && file.suffix(2) == ["-m", "/models/a.gguf"])
    }
}

/// llama.cpp the whole way, in AI Studio's own folders, so the model stays for the app: `STUDIO_LLAMA_LIVE=1`, and
/// `STUDIO_LLAMA_MODEL` for another GGUF than gpt-oss-20b. Installs the engine from its release if it isn't, starts
/// the model (downloading it the first time), runs the Check, then a review-sized request from `STUDIO_LLAMA_PROMPT`
/// (a file), and prints what it measured.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LLAMA_LIVE"] != nil))
struct LiveLlamaTests {
    @Test(.timeLimit(.minutes(60))) @MainActor func runsAGGUFModel() async throws {
        let environment = ProcessInfo.processInfo.environment
        if LlamaInstaller.installed() == nil {
            try await LlamaInstaller.tool().install(try await LlamaInstaller.tool().latest())
        }
        let model = environment["STUDIO_LLAMA_MODEL"] ?? EngineSettings.suggestedGGUF[0]
        let backend = LocalEngineBackend(engine: .llamacpp, quantization: nil, contextLength: nil)
        defer { LocalEngine.llama.stop() }
        let started = ContinuousClock.now
        _ = try await LocalEngine.llama.endpoint(for: EngineSettings(model: model, quantization: nil))
        print("LLAMA ready after \(ContinuousClock.now - started), memory \(LocalEngine.llama.memoryFootprint.map { $0 / 1_048_576 } ?? 0) MB")
        for round in 1...2 {
            let check = try await ModelCheck.run(backend, model: model)
            print("LLAMA check \(round): first words \(check.firstTextSeconds) s, \(check.tokensPerSecond ?? 0) tokens/s, tools \(check.callsTools)")
            #expect(check.callsTools)
        }
        guard let path = environment["STUDIO_LLAMA_PROMPT"], let prompt = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let clock = ContinuousClock()
        let start = clock.now
        var first: ContinuousClock.Instant?
        var text = ""
        var usage: TokenUsage?
        let request = ModelRequest(model: model, system: "You review code changes. Be concise: blockers, remarks, fine.",
                                   messages: [.user("Review this change:\n\n" + prompt)], tools: [], maxTokens: 1200)
        for try await event in backend.stream(request) {
            switch event {
            case .text(let chunk):
                if first == nil, !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { first = clock.now }
                text += chunk
            case .thinking, .toolCall: break
            case .finished(let turn): usage = turn.usage
            }
        }
        let end = clock.now
        let writing = ModelCheck.seconds(end - (first ?? end))
        print("LLAMA review: prompt \(usage?.input ?? 0) tokens, first words \(ModelCheck.seconds((first ?? end) - start)) s, \(Double(usage?.output ?? 0) / max(writing, 0.01)) tokens/s over \(usage?.output ?? 0) tokens")
        print("LLAMA review text:\n" + text)
    }
}
