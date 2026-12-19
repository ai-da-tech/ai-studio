import AgentKit
import CryptoKit
import Foundation
@testable import LocalInference
import Testing
import Updates

@Suite struct LocalEngineTests {
    @Test func migratesLocalChoicesWithoutChangingOtherProviders() throws {
        let suite = "migration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = ["provider", "agent.dev.provider", "inline"]
        for key in keys { defaults.set("localEngine", forKey: key) }
        defaults.set("base", forKey: "agent.dev.model")
        defaults.set("base", forKey: "inlineModel")
        defaults.set("other", forKey: "agent.review.provider")
        defaults.set("kept", forKey: "agent.review.model")
        defaults.set("chosen.gguf", forKey: "model.llamaCpp")
        for _ in 0..<2 {
            EngineSettings.migratePreferences(in: defaults, providerKey: "provider", inlineProviderKey: "inline",
                                              inlineModelKey: "inlineModel", provider: "llamaCpp")
        }
        for key in keys { #expect(defaults.string(forKey: key) == "llamaCpp") }
        #expect(defaults.string(forKey: "agent.dev.model") == nil)
        #expect(defaults.string(forKey: "inlineModel") == nil)
        #expect(defaults.string(forKey: "agent.review.model") == "kept")
        #expect(defaults.string(forKey: "model.llamaCpp") == "chosen.gguf")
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
        let fromHub = LocalEngine.llamaArguments(for: EngineSettings(model: "ggml-org/gpt-oss-20b-GGUF"), port: 5000)
        #expect(fromHub.starts(with: ["--host", "127.0.0.1", "--port", "5000", "--no-ui", "-np", "1", "-c", "32768"]))
        #expect(fromHub.suffix(2) == ["-hf", "ggml-org/gpt-oss-20b-GGUF"])
        let file = LocalEngine.llamaArguments(for: EngineSettings(model: "/models/a.gguf", contextLength: 16384), port: 5000)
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
        let backend = LocalEngineBackend(contextLength: nil)
        defer { LocalEngine.llama.stop() }
        let started = ContinuousClock.now
        _ = try await LocalEngine.llama.endpoint(for: EngineSettings(model: model))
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
