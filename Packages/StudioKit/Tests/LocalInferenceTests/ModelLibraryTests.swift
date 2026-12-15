import Foundation
import Testing
@testable import LocalInference

@Suite struct ModelHubTests {
    @Test func readsTheNextPageAndTheCard() throws {
        let header = #"<https://huggingface.co/api/models?filter=safetensors&limit=100&cursor=eyJ9>; rel="next""#
        #expect(ModelHub.nextLink(header)?.absoluteString == "https://huggingface.co/api/models?filter=safetensors&limit=100&cursor=eyJ9")
        #expect(ModelHub.nextLink(#"<https://elsewhere.example/x>; rel="next""#) == nil)
        #expect(ModelHub.nextLink(#"<https://huggingface.co/api/models?cursor=a>; rel="prev""#) == nil)
        #expect(ModelHub.searchURL("qwen", sort: .trendingScore, limit: 100).query?.contains("sort=trendingScore") == true)
        // By the task: an embedding model tagged text-generation isn't one that writes text.
        let query = ModelHub.searchURL("qwen", sort: .trendingScore, limit: 100).query ?? ""
        #expect(query.contains("pipeline_tag=text-generation") && !query.contains("filter=text-generation"))

        let card = HubCard.parse(Data("""
            {"id":"a/b","cardData":{"base_model":"Qwen/Qwen3-4B-Base","base_model_relation":"finetune","language":["en","zh"]},
             "lastModified":"2025-09-17T06:56:53.000Z","createdAt":"2025-08-05T10:58:03.000Z"}
            """.utf8))
        #expect(card?.baseModels == ["Qwen/Qwen3-4B-Base"] && card?.relation == "finetune" && card?.languages == ["en", "zh"])
        #expect(card?.modified != nil && card?.created != nil)
    }

    @Test func readsTheSearchAndTheFiles() throws {
        let search = Data("""
            [{"id":"Qwen/Qwen3-4B","downloads":10,"likes":3,"gated":false,"tags":["safetensors","license:apache-2.0"],"safetensors":{"total":4022468096}},
             {"id":"meta-llama/Llama-3.2-1B","downloads":5,"gated":"manual"},{"nothing":1}]
            """.utf8)
        let models = try ModelHub.parseSearch(search)
        #expect(models.map(\.id) == ["Qwen/Qwen3-4B", "meta-llama/Llama-3.2-1B"])
        #expect(models[0].license == "apache-2.0" && !models[0].isGated && models[0].name == "Qwen3-4B")
        #expect(models[1].isGated)
        #expect(models[0].size == "4B" && models[1].size == nil)
        #expect(!models[0].isPrequantized)
        #expect(HubModel(id: "Qwen/Qwen3-8B-MLX-4bit", tags: ["mlx", "safetensors", "4-bit"]).isPrequantized)
        #expect(HubModel(id: "Qwen/Qwen3-8B-FP8", tags: ["transformers", "fp8"]).isPrequantized)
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

    @Test func keepsWhatTheEngineLoads() {
        let files = ["config.json", "README.md", "LICENSE", ".gitattributes", "merges.txt", "tokenizer.model", "chat_template.jinja",
                     "model-00001-of-00002.safetensors", "model.safetensors.index.json", "pytorch_model.bin", "original/consolidated.pth"]
            .map { HubFile(path: $0, size: 1) }
        #expect(ModelHub.needed(files).map(\.path) == ["config.json", "merges.txt", "tokenizer.model", "chat_template.jinja",
                                                         "model-00001-of-00002.safetensors", "model.safetensors.index.json"])
        #expect(ModelHub.needed([HubFile(path: "config.json", size: 1), HubFile(path: "model.gguf", size: 1)]).isEmpty)
    }

    @Test func estimatesTheMemoryAModelNeeds() {
        // An 8B model: 16 GB of 16-bit weights, about 4.6 GB at 4 bits and 1.5 GB for the rest.
        let four = MemoryEstimate.bytes(weights: 16_000_000_000, quantization: "4")
        #expect(four > 5_000_000_000 && four < 7_000_000_000)
        #expect(MemoryEstimate.bytes(weights: 16_000_000_000, quantization: nil) > 17_000_000_000)
        #expect(MemoryEstimate.fit(four, memory: 16 << 30) == .fits)
        #expect(MemoryEstimate.fit(12 << 30, memory: 16 << 30) == .tight)
        #expect(MemoryEstimate.fit(17_500_000_000, memory: 16 << 30) == .tooLarge)
    }

    @Test func listsTheLibraryAndTheCache() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "models-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        for folder in ["library/Qwen/Qwen3-4B", "library/Qwen/Qwen3-8B.partial", "library/x/empty", "models--mistralai--Ministral-3-8B", "other"] {
            try files.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: root.appending(path: "library/Qwen/Qwen3-4B/config.json"))
        try Data("{}".utf8).write(to: root.appending(path: "library/Qwen/Qwen3-8B.partial/config.json"))
        let models = ModelLibrary.models(in: root)
        #expect(models.map(\.id) == ["mistralai/Ministral-3-8B", "Qwen/Qwen3-4B"])
        #expect(models[0].isCached && models[0].engineModel == "mistralai/Ministral-3-8B")
        #expect(!models[1].isCached && models[1].engineModel == "Qwen/Qwen3-4B")
        let library = root.appending(path: "library")
        #expect(ModelLibrary.resolve("Qwen/Qwen3-4B", in: library).hasSuffix("library/Qwen/Qwen3-4B"))
        #expect(ModelLibrary.resolve("Qwen/Qwen3-8B", in: library) == "Qwen/Qwen3-8B")
        #expect(ModelLibrary.resolve("/some/folder", in: library) == "/some/folder")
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
        #expect(models.allSatisfy { $0.engine == .llamacpp })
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

/// Against Hugging Face itself: `STUDIO_HUB_LIVE=1`. Finds a small model, reads its files and downloads one,
/// checked against its SHA-256.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_HUB_LIVE"] != nil))
struct LiveModelHubTests {
    @Test func searchesAndDownloads() async throws {
        let models = try await ModelHub.search("Qwen3-0.6B", limit: 5)
        #expect(models.contains { $0.id == "Qwen/Qwen3-0.6B" && $0.parameters != nil })
        let files = try await ModelHub.files(of: "Qwen/Qwen3-0.6B")
        let needed = ModelHub.needed(files)
        #expect(needed.contains { $0.path == "config.json" } && ModelHub.weightsSize(needed) > 1_000_000_000)
        let config = try #require(needed.first { $0.path == "config.json" })
        let written = Mutex<Int64>(0)
        let file = try await FileDownload.fetch(ModelHub.url(of: config.path, in: "Qwen/Qwen3-0.6B")) { bytes in written.withLock { $0 = bytes } }
        defer { try? FileManager.default.removeItem(at: file) }
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.size] as? NSNumber)
        #expect(size.int64Value == config.size)
    }
}

import Synchronization

/// The whole way, as Settings → Local Models goes, in a folder of its own: `STUDIO_ENGINE_LIVE=1`, and
/// `STUDIO_ENGINE_DIR=<folder>` to keep the engine and the model between runs. Installs mistral.rs from its release,
/// downloads Qwen3-0.6B from Hugging Face checked file by file, runs it from its folder and asks it something.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ENGINE_LIVE"] != nil))
struct LiveLocalModelTests {
    @Test(.timeLimit(.minutes(30))) func downloadsAModelAndRunsIt() async throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = environment["STUDIO_ENGINE_DIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? FileManager.default.temporaryDirectory.appending(path: "engine-\(UUID().uuidString.prefix(8))")
        defer { if environment["STUDIO_ENGINE_DIR"] == nil { try? FileManager.default.removeItem(at: folder) } }
        let engineFolder = folder.appending(path: "engine")
        let installed = try await {
            if let installed = EngineInstaller.installed(in: engineFolder) { return installed }
            return try await EngineInstaller.install(try await EngineInstaller.latest(), in: engineFolder)
        }()

        let id = "Qwen/Qwen3-0.6B"
        let library = folder.appending(path: "library")
        let model = FileManager.default.fileExists(atPath: ModelLibrary.folder(for: id, in: library).appending(path: "config.json").path(percentEncoded: false))
            ? ModelLibrary.folder(for: id, in: library)
            : try await ModelDownloads.fetch(id, files: ModelHub.needed(try await ModelHub.files(of: id)), into: library)
        #expect(ModelLibrary.models(in: folder).contains { $0.id == id && !$0.isCached })

        let port = try LocalEngine.freePort()
        let process = Process()
        process.executableURL = installed.executable
        let settings = EngineSettings(model: ModelLibrary.resolve(id, in: library), quantization: "4", contextLength: 4096)
        #expect(settings.model.hasPrefix("/") && model.path(percentEncoded: false).hasPrefix(settings.model))
        process.arguments = LocalEngine.arguments(for: settings, port: port, cache: folder.appending(path: "cache"))
        let log = folder.appending(path: "engine.log")
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let output = try FileHandle(forWritingTo: log)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { process.terminate() }

        let base = URL(string: "http://127.0.0.1:\(port)/v1")!
        var served: String?
        for _ in 0..<600 where served == nil {
            guard process.isRunning else { break }
            served = await LocalEngine.listedModel(at: base)
            if served == nil { try await Task.sleep(for: .seconds(1)) }
        }
        let name = try #require(served, "The engine didn't list the model: \(String(decoding: (try? Data(contentsOf: log)) ?? Data(), as: UTF8.self).suffix(2000))")

        var request = URLRequest(url: base.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": name, "max_tokens": 64,
            "messages": [["role": "user", "content": "What is the capital of France? Answer in one word. /no_think"]],
        ])
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let answer = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String ?? ""
        print("Engine \(installed.tag), \(name): \(answer.debugDescription) — \(String(decoding: data, as: UTF8.self).prefix(800))")
        #expect(answer.localizedCaseInsensitiveContains("paris"))
    }
}

@Suite struct SamplingTests {
    @Test func eachEngineGetsItsOwnNames() {
        let sampling = Sampling(temperature: 1, topP: 0.95, topK: 20, minP: 0, repetitionPenalty: 1.05, presencePenalty: 0.5, thinking: false)
        let llama = sampling.body(for: .llamacpp)
        #expect(llama["repeat_penalty"] == .number(1.05) && llama["repetition_penalty"] == nil)
        #expect(sampling.body(for: .mistralrs)["repetition_penalty"] == .number(1.05))
        #expect(llama["min_p"] == .number(0) && llama["top_k"] == .number(20))
        #expect(llama["chat_template_kwargs"] == .object(["enable_thinking": .bool(false)]))
        #expect(Sampling().body(for: .llamacpp).isEmpty)
    }

    @Test func keptForEachModelWithTheCardsUntilSet() throws {
        let defaults = try #require(UserDefaults(suiteName: "sampling-\(UUID().uuidString)"))
        #expect(Sampling.stored(.llamacpp, model: "openbmb/MiniCPM5-15B-A2.5B-GGUF:Q4_K_M", in: defaults).minP == 0)
        #expect(Sampling.stored(.llamacpp, model: "someone/Other-GGUF", in: defaults).isEmpty)
        Sampling.store(Sampling(temperature: 0.3), .llamacpp, model: "someone/Other-GGUF", in: defaults)
        #expect(Sampling.stored(.llamacpp, model: "someone/Other-GGUF", in: defaults).temperature == 0.3)
        #expect(Sampling.stored(.mistralrs, model: "someone/Other-GGUF", in: defaults).isEmpty)
    }
}
