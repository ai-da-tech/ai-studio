import AgentKit
import Foundation
@testable import LocalInference
import Testing

@Suite struct ModelHostTests {
    #if arch(arm64)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ENGINE_ROLLBACK_LIVE"] != nil))
    func installAndRestoreOfficialBuilds() async throws {
        let tags = (ProcessInfo.processInfo.environment["STUDIO_ENGINE_ROLLBACK_LIVE"] ?? "")
            .split(separator: ",").map(String.init)
        try #require(tags.count == 2 && tags[0] != tags[1])
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = LlamaInstaller.tool(in: folder)
        for tag in tags {
            let archive = try await EngineArchive.download(build: tag)
            let installed = try await tool.install(archive.release, verifyAndKeepPrevious: true,
                                                   transport: archive.localTransport)
            #expect(installed.tag == tag)
            #expect(tool.installed() == installed)
        }
        let prior = try #require(tool.previous())
        #expect(prior.tag == tags[0])
        try tool.restore(prior)
        #expect(tool.installed() == prior)
        #expect(tool.previous() == nil)
        #expect(FileManager.default.isExecutableFile(atPath: prior.executable.path))
    }
    #endif

    @Test func validatesToolAndJSONWithoutExecution() {
        let city = ToolCall(id: "1", name: "get_weather", arguments: .object(["city": .string("Paris")]))
        #expect(ModelCheck.validTool([city]))
        #expect(!ModelCheck.validTool([city, city]))
        #expect(!ModelCheck.validTool([ToolCall(id: "1", name: "get_weather")]))
        #expect(!ModelCheck.validTool([ToolCall(id: "1", name: "get_weather", arguments: .object(["city": .number(1)]))]))
        #expect(ModelCheck.validObject(#"{"city":"Paris","count":2}"#))
        #expect(!ModelCheck.validObject(#"{"city":"Paris","count":"2"}"#))
        #expect(!ModelCheck.validObject(#"{"city":"Paris","count":2,"extra":false}"#))
    }

    @Test func cachedModelSymlinkPreservesGGUFName() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let blob = folder.appending(path: "blob")
        let alias = folder.appending(path: "cache.gguf")
        try Data([1]).write(to: blob)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: blob)
        #expect(try ModelHostRequest.localGGUF(alias.path).path == alias.path)
    }

    @Test func hostOperations() async throws {
        let status = try await ModelHostRequest.status.execute()
        #expect(status.contains("RAM"))
        #expect(throws: CocoaError.self) { try ModelHostRequest.localGGUF("repo/model") }
        await #expect(throws: CocoaError.self) {
            try await ModelHostRequest.receive(try ModelHostRequest.restore.encoded().base64EncodedString())
        }
        let training = try ModelHostRequest.train(model: "/tmp/example.gguf", train: "input", validation: "holdout").encoded()
        let object = try #require(JSONSerialization.jsonObject(with: training) as? [String: [String: String]])
        #expect(Set(object["train"]?.keys.map { $0 } ?? []) == ["model", "train", "validation"])
    }
}

@Suite struct ContextComparisonTests {
    @Test func rulesAndCodeRemainIsolated() {
        let requests = ContextComparison.Variant.allCases.map {
            ContextComparison.request($0, model: "test", prompt: "question", rules: "rules", code: "let x = 1")
        }
        #expect(requests.map(\.system) == ["", "rules", "rules"])
        #expect(requests.allSatisfy { $0.tools.isEmpty && $0.maxTokens == 1024 })
        #expect(requests[0].messages[0].text == "question")
        #expect(requests[1].messages[0].text == "question")
        #expect(requests[2].messages[0].text.contains("let x = 1"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_CONTEXT_LIVE"] == "1"))
    @MainActor func realComparison() async throws {
        defer { LocalEngine.llama.stop() }
        let path = try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"])
        let run = try await ContextComparison.run(settings: EngineSettings(model: path, contextLength: 4096),
            prompt: "Reply only with the number in the code or 0 if no code is provided.",
            rules: "Use digits.", code: "let x = 7") { _ in }
        #expect(run.rows.count == 3)
        for row in run.rows {
            #expect(row.total > 0)
            #expect(row.peakMemory != nil)
            print(row.id, row.total, row.first ?? -1, row.peakMemory ?? 0, row.truncated)
        }
    }
}
