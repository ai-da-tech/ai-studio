import Foundation
@testable import LocalInference
import Store
import Testing

@Suite struct ReviewBenchmarkTests {
    static func dataset(_ name: String = "swift-review") throws -> ProjectDataset {
        let root = (0..<5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try ProjectDataset.open(in: root.appending(path: "docs/examples/\(name)"))
    }

    @Test func balancedReviewCases() throws {
        let project = try Self.dataset("studio-review")
        let generic = try Self.dataset()
        #expect(project.files.prefix(2) == generic.files.prefix(2))
        let cases = project.files[2].split(separator: "\n")
        #expect(cases.count == 12)
        #expect(cases.filter { $0.contains("\"BUG\"") }.count == 6)
        #expect(cases.filter { $0.contains("\"OK\"") }.count == 6)
        let rows = generic.files[2].split(separator: "\n")
        #expect(rows.count == 20)
        #expect(rows.filter { $0.contains("\"BUG\"") }.count == 10)
        #expect(rows.filter { $0.contains("\"OK\"") }.count == 10)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REVIEW_LIVE"] == "1"))
    @MainActor func compareReviewCases() async throws {
        let model = URL(filePath: try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"]))
        let project = ProcessInfo.processInfo.environment["STUDIO_REVIEW_PROJECT"] == "1"
        let data = try Self.dataset(project ? "studio-review" : "swift-review")
        let count = project ? 12 : 20
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root); LocalEngine.llama.stop() }
        let training = AdapterTraining(model: model, iterations: 10, rank: 4, depth: ProcessInfo.processInfo.environment["STUDIO_ATTENTION"] == "gradient" ? .gradient : .allSupported)
        let file = try await training.run(train: data.files[0], validation: data.files[1], in: root) { print($0) }
        let record = try Data(contentsOf: URL(filePath: file.path + ".training.json"))
        let receipt = try JSONDecoder().decode(AdapterTraining.Receipt.self, from: record)
        if let before = receipt.attentionValidationLoss {
            let final = try #require(receipt.validationLoss)
            #expect(final <= before)
        }
        if training.depth == .gradient {
            let trace = try #require(receipt.gradientTrace)
            #expect(trace.losses.count == AttentionGradient.steps)
            #expect((trace.selectedStep == 0) == (receipt.attentionLayers?.isEmpty == true))
        }
        let run = try await AdapterEvaluation.run(model: model, adapter: file, dataset: data, directAnswers: true) { _, _ in }
        #expect(run.pairs.count == count)
        let scores = run.summary(votes: [:])
        for (name, performance) in [("base", scores.base), ("adapter", scores.adapted)] {
            let counts = try #require(performance.review)
            #expect(counts.hits + counts.correctClean == performance.exactMatches)
            #expect(counts.hits + counts.misses + counts.falseAlarms + counts.correctClean + counts.invalid == count)
            print(name, counts)
        }
    }
}

extension ReviewBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_PROFILE_RECOVERY"] == "1"), .timeLimit(.minutes(10)))
    @MainActor func profileRecoveryAcrossInstalledBuilds() async throws {
        let model = URL(filePath: try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"]))
        let source = LlamaInstaller.tool()
        let current = try #require(source.installed())
        let previous = try #require(source.previous())
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let engine = LocalEngine(installation: root)
        defer {
            engine.stop()
            LocalEngine.llama.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let tool = LlamaInstaller.tool(in: root)
        for build in [current, previous] {
            try FileManager.default.copyItem(at: build.executable.deletingLastPathComponent(), to: root.appending(path: build.tag))
        }
        try Data(current.tag.utf8).write(to: root.appending(path: "current"))
        let data = try Self.dataset("studio-review")
        let training = AdapterTraining(model: model, iterations: 10, rank: 4, depth: .allSupported)
        let adapter = try await training.run(train: data.files[0], validation: data.files[1], in: root) { _ in }
        LocalEngine.llama.stop()
        var settings = EngineSettings(model: model.path, contextLength: 8192)
        settings.adapter = adapter.path
        let sampling = Sampling(temperature: 0.1, topK: 12, thinking: false)
        let backend = LocalEngineBackend(settings: settings, sampling: sampling, instance: engine)
        let before = try await ModelCheck.run(backend, model: settings.model)
        try #require(!before.sample.isEmpty)
        var profile = CheckedProfile(settings: settings, idleMinutes: 10, sampling: sampling, build: current.tag, callsTools: before.callsTools)
        profile.files = try await ProfileFiles.capture(settings)
        let history = try profile.recording(in: Data())
        engine.stop()
        try Data(previous.tag.utf8).write(to: root.appending(path: "current"))
        try Data(current.tag.utf8).write(to: root.appending(path: ".previous"))
        try #require(tool.installed()?.tag == previous.tag)
        var base = settings
        base.adapter = nil
        _ = try await engine.endpoint(for: base, reload: true)
        engine.stop()
        let saved = try #require(CheckedProfile.history(history).first)
        let prior = try #require(tool.previous())
        try #require(prior.tag == saved.build)
        try tool.restore(prior)
        try #require(tool.installed()?.tag == saved.build)
        let files = try #require(saved.files)
        let pinned = try await files.verifiedSettings(saved.settings)
        try #require(pinned == settings)
        let restored = LocalEngineBackend(settings: pinned, sampling: saved.sampling, instance: engine)
        let after = try await ModelCheck.run(restored, model: pinned.model)
        try #require(saved.accepts(after))
        saved.apply(modelKey: "test.model", in: defaults)
        #expect(defaults.string(forKey: "test.model") == model.path)
        #expect(defaults.string(forKey: EngineSettings.adapterKey(settings.model)) == adapter.path)
        #expect(Sampling.stored(model: settings.model, in: defaults) == sampling)
        #expect(defaults.integer(forKey: "llamaCpp.contextLength") == 8192)
        #expect(defaults.integer(forKey: "llamaCpp.idleMinutes") == 10)
    }
}
