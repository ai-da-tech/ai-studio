import Foundation
import Testing
@testable import LocalInference

@Suite struct ModelHubTests {
    @Test func pinnedRevisionMatchesMetadata() throws {
        let sha = String(repeating: "a", count: 40)
        let metadata = try JSONEncoder().encode(["sha": sha])
        #expect(try ModelHub.resolvedRevision(metadata, requested: sha.uppercased()) == sha)
        #expect(throws: CocoaError.self) {
            try ModelHub.resolvedRevision(metadata, requested: String(repeating: "b", count: 40))
        }
        #expect(!ModelHub.validRevision("../main"))
        #expect(!ModelHub.validRevision("abc123"))
        #expect(!ModelHub.validRevision(String(repeating: "z", count: 40)))
    }

    @Test func readsTheNextPageAndTheCard() throws {
        let header = #"<https://huggingface.co/api/models?filter=gguf&limit=100&cursor=eyJ9>; rel="next""#
        #expect(ModelHub.nextLink(header)?.absoluteString == "https://huggingface.co/api/models?filter=gguf&limit=100&cursor=eyJ9")
        #expect(ModelHub.nextLink(#"<https://elsewhere.example/x>; rel="next""#) == nil)
        #expect(ModelHub.nextLink(#"<https://huggingface.co/api/models?cursor=a>; rel="prev""#) == nil)
        #expect(ModelHub.searchURL("qwen", sort: .trendingScore, limit: 100).query?.contains("sort=trendingScore") == true)
        // By the task: an embedding model tagged text-generation isn't one that writes text.
        let query = ModelHub.searchURL("qwen", sort: .trendingScore, limit: 100).query ?? ""
        #expect(query.contains("pipeline_tag=text-generation") && query.contains("filter=gguf"))

        let card = HubCard.parse(Data("""
            {"id":"a/b","cardData":{"base_model":"Qwen/Qwen3-4B-Base","base_model_relation":"finetune","language":["en","zh"]},
             "lastModified":"2025-09-17T06:56:53.000Z","createdAt":"2025-08-05T10:58:03.000Z"}
            """.utf8))
        #expect(card?.baseModels == ["Qwen/Qwen3-4B-Base"] && card?.relation == "finetune" && card?.languages == ["en", "zh"])
        #expect(card?.modified != nil && card?.created != nil)
    }

    @Test func readsTheSearchAndTheFiles() throws {
        let search = Data("""
            [{"id":"Qwen/Qwen3-4B","downloads":10,"likes":3,"gated":false,"tags":["gguf","license:apache-2.0"],"gguf":{"total":4022468096}},
             {"id":"meta-llama/Llama-3.2-1B","downloads":5,"gated":"manual"},{"nothing":1}]
            """.utf8)
        let models = try ModelHub.parseSearch(search)
        #expect(models.map(\.id) == ["Qwen/Qwen3-4B", "meta-llama/Llama-3.2-1B"])
        #expect(models[0].license == "apache-2.0" && !models[0].isGated && models[0].name == "Qwen3-4B")
        #expect(models[1].isGated)
        #expect(models[0].size == "4B" && models[1].size == nil)
        #expect(HubModel(id: "a/b", parameters: 751_632_384).size == "752M")
        #expect(HubModel(id: "a/b", parameters: 1_720_574_976).size == "1.7B")
        #expect(HubModel(id: "a/b", parameters: 685_355_329_792).size == "685B")

        let tree = Data("""
            [{"type":"file","path":"config.json","size":726},
             {"type":"file","path":"model.safetensors","size":3441185608,"lfs":{"oid":"169ad5","size":3441185608}},
             {"type":"directory","path":"original","size":0}]
            """.utf8)
        let files = try ModelHub.parseTree(tree)
        #expect(files == [HubFile(path: "config.json", size: 726), HubFile(path: "model.safetensors", size: 3441185608, sha256: "169ad5")])
    }

    @Test func keepsOnlyStandaloneGGUFVariants() {
        let files = ["model.gguf", "model.safetensors", "mmproj-f16.gguf", "adapter.gguf", "../file.gguf",
                     "split-00001-of-00002.gguf"].map { HubFile(path: $0, size: 1) }
        #expect(ModelHub.variants(files) == [files[0]])
    }

    @Test func estimatesTheMemoryAModelNeeds() {
        let four = MemoryEstimate.bytes(weights: 4_600_000_000)
        #expect(four > 5_000_000_000 && four < 7_000_000_000)
        #expect(MemoryEstimate.bytes(weights: 16_000_000_000) > 17_000_000_000)
        #expect(MemoryEstimate.fit(four, memory: 16 << 30) == .fits)
        #expect(MemoryEstimate.fit(12 << 30, memory: 16 << 30) == .tight)
        #expect(MemoryEstimate.fit(17_500_000_000, memory: 16 << 30) == .tooLarge)
    }

    @Test func listsTheLibraryAndTheCache() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "models-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "gguf/library/test/my-model")
        let file = folder.appending(path: "test-Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: file)
        try FileManager.default.createDirectory(at: root.appending(path: "models--old--one"), withIntermediateDirectories: true)
        let models = ModelLibrary.models(in: root)
        #expect(models.count == 1)
        let launchPath = try #require(models.first?.engineModel)
        #expect(URL(filePath: launchPath).resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
        #expect(try Data(contentsOf: URL(filePath: launchPath)) == Data("GGUF".utf8))
        #expect(models.first?.quantization == "Q4_K_M")
    }

    @Test func listsLlamaCppModels() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "models-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let gguf = root.appending(path: "gguf")
        for folder in ["models--ggml-org--gpt-oss-20b-GGUF/snapshots/a", "models--openbmb--MiniCPM5-15B-A2.5B-GGUF/snapshots/b",
                       "models--unsloth--Downloading-GGUF/blobs"] {
            try files.createDirectory(at: gguf.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data().write(to: gguf.appending(path: "models--ggml-org--gpt-oss-20b-GGUF/snapshots/a/gpt-oss-20b-MXFP4.gguf"))
        try Data().write(to: gguf.appending(path: "models--openbmb--MiniCPM5-15B-A2.5B-GGUF/snapshots/b/MiniCPM5-15B-A2.5B-Q4_K_M.gguf"))
        try Data().write(to: gguf.appending(path: "models--unsloth--Downloading-GGUF/blobs/x.downloadInProgress"))
        let models = ModelLibrary.models(in: root)
        #expect(models.map(\.id) == ["ggml-org/gpt-oss-20b-GGUF", "openbmb/MiniCPM5-15B-A2.5B-GGUF"])
        #expect(models[0].engineModel == "ggml-org/gpt-oss-20b-GGUF")
        #expect(models[1].engineModel == "openbmb/MiniCPM5-15B-A2.5B-GGUF:Q4_K_M")
        #expect(ModelLibrary.ggufQuantization("model-IQ4_XS") == "IQ4_XS")
        #expect(ModelLibrary.ggufQuantization("Qwen3-4B") == nil)
    }

    @Test func hashesAFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        #expect(try ModelLibrary.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
/// Optional integration test against the public catalogue.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_HUB_LIVE"] != nil))
struct LiveModelHubTests {
    @Test func reloadSnapshotByCommit() async throws {
        let id = "Qwen/Qwen2.5-0.5B-Instruct-GGUF"
        let latest = try await ModelHub.snapshot(of: id)
        let revision = try #require(latest.files.first?.revision)
        let pinned = try await ModelHub.snapshot(of: id, revision: revision)
        #expect(pinned.files == latest.files)
    }

    @Test func searchesGGUFModels() async throws {
        let models = try await ModelHub.search("Qwen", limit: 5)
        #expect(!models.isEmpty)
        #expect(models.allSatisfy { $0.tags.contains("gguf") })
    }
}

@Suite struct SamplingTests {
    @Test func llamaSamplingFields() {
        let sampling = Sampling(temperature: 1, topP: 0.95, topK: 20, minP: 0, repetitionPenalty: 1.05, presencePenalty: 0.5, thinking: false)
        let llama = sampling.body()
        #expect(llama["repeat_penalty"] == .number(1.05) && llama["repetition_penalty"] == nil)
        #expect(llama["min_p"] == .number(0) && llama["top_k"] == .number(20))
        #expect(llama["chat_template_kwargs"] == .object(["enable_thinking": .bool(false)]))
        #expect(Sampling().body().isEmpty)
    }

    @Test func keptForEachModelWithTheCardsUntilSet() throws {
        let defaults = try #require(UserDefaults(suiteName: "sampling-\(UUID().uuidString)"))
        #expect(Sampling.stored(model: "openbmb/MiniCPM5-15B-A2.5B-GGUF:Q4_K_M", in: defaults).minP == 0)
        #expect(Sampling.stored(model: "someone/Other-GGUF", in: defaults).isEmpty)
        Sampling.store(Sampling(temperature: 0.3), model: "someone/Other-GGUF", in: defaults)
        #expect(Sampling.stored(model: "someone/Other-GGUF", in: defaults).temperature == 0.3)
    }
}
