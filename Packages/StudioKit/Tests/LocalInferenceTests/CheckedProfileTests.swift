import Foundation
@testable import LocalInference
import Testing

@Suite struct CheckedProfileTests {
    @Test func boundedHistoryAndRestoration() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var history = Data()
        for index in [1, 2, 3, 4, 2] {
            var settings = EngineSettings(model: "model-\(index)", contextLength: 8192)
            settings.adapter = index == 2 ? nil : "adapter.gguf"
            let profile = CheckedProfile(settings: settings, idleMinutes: 15, sampling: Sampling(topK: 23), build: "b1", callsTools: true)
            history = try profile.recording(in: history)
        }
        let profiles = CheckedProfile.history(history)
        #expect(profiles.map { $0.settings.model } == ["model-2", "model-4", "model-3"])
        let selected = try #require(profiles.first)
        defaults.set("other", forKey: EngineSettings.adapterKey("model-2"))
        selected.apply(modelKey: "model", in: defaults)
        #expect(defaults.string(forKey: "model") == "model-2")
        #expect(defaults.string(forKey: EngineSettings.adapterKey("model-2")) == nil)
        #expect(defaults.integer(forKey: "llamaCpp.contextLength") == 8192)
        #expect(defaults.integer(forKey: "llamaCpp.idleMinutes") == 15)
        #expect(Sampling.stored(model: "model-2", in: defaults).topK == 23)
        #expect(!selected.accepts(ModelCheck(firstTextSeconds: 1, tokensPerSecond: nil, callsTools: false, sample: "ok")))
        #expect(!selected.accepts(ModelCheck(firstTextSeconds: 1, tokensPerSecond: nil, callsTools: true, sample: " ")))
        #expect(selected.accepts(ModelCheck(firstTextSeconds: 1, tokensPerSecond: nil, callsTools: true, sample: "ok")))
    }
}

extension CheckedProfileTests {
    @Test func pinsAllPartsAndAdapterAcrossCacheChanges() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let cache = root.appending(path: "models--owner--model/snapshots")
        let folder = cache.appending(path: "rev1")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appending(path: "model-Q4_K_M-00001-of-00002.gguf")
        let second = folder.appending(path: "model-Q4_K_M-00002-of-00002.gguf")
        let adapter = root.appending(path: "adapter.gguf")
        let blob = root.appending(path: "blob")
        try Data("one".utf8).write(to: blob)
        try fm.createSymbolicLink(at: first, withDestinationURL: blob)
        try Data("two".utf8).write(to: second)
        try Data("lora".utf8).write(to: adapter)
        var source = EngineSettings(model: "owner/model:Q4_K_M")
        source.adapter = adapter.path
        let settings = source
        let files = try #require(try await ProfileFiles.capture(settings, cache: root))
        #expect(files.weights.count == 2)
        let newer = cache.appending(path: "rev2")
        try fm.createDirectory(at: newer, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: newer.appending(path: "model-Q4_K_M.gguf"))
        #expect(try await ProfileFiles.capture(settings, cache: root) == nil)
        let pinned = try await files.verifiedSettings(settings)
        #expect(URL(filePath: pinned.model).resolvingSymlinksInPath() == first.resolvingSymlinksInPath())
        #expect(pinned.model.contains("/rev1/"))
        var profile = CheckedProfile(settings: pinned, idleMinutes: 5, sampling: Sampling(), build: "b2", callsTools: true)
        profile.files = files
        let backup = try await profile.backup(in: root)
        let manifest = try #require(backup.files)
        #expect(backup.settings.model != pinned.model)
        try Data("new".utf8).write(to: second)
        await #expect(throws: ProfileFiles.Failure.self) { try await files.verifiedSettings(settings) }
        try Data("two".utf8).write(to: second)
        try Data("diff".utf8).write(to: adapter)
        await #expect(throws: ProfileFiles.Failure.self) { try await files.verifiedSettings(settings) }
        let changed = profile
        await #expect(throws: ProfileFiles.Failure.self) { try await changed.backup(in: root) }
        #expect(try fm.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".profile-") })
        try fm.removeItem(at: first)
        try fm.removeItem(at: blob)
        #expect(try await manifest.verifiedSettings(backup.settings) == backup.settings)
        let moved = root.appending(path: "moved folder")
        try fm.moveItem(at: URL(filePath: backup.settings.model).deletingLastPathComponent(), to: moved)
        let opened = try await CheckedProfile.openBackup(in: moved)
        let movedFiles = try #require(opened.files)
        #expect(try await movedFiles.verifiedSettings(opened.settings) == opened.settings)
        let savedAdapter = URL(filePath: try #require(opened.settings.adapter))
        try fm.removeItem(at: savedAdapter)
        try fm.createSymbolicLink(at: savedAdapter, withDestinationURL: adapter)
        await #expect(throws: ProfileFiles.Failure.self) { try await CheckedProfile.openBackup(in: moved) }
        await #expect(throws: (any Error).self) { try await files.verifiedSettings(settings) }
    }
}
