import Foundation
import Testing
@testable import LocalInference

@Suite struct ModelSpecTests {
    /// Qwen/Qwen3-4B's config, as Hugging Face has it.
    static let qwen = """
        {"architectures":["Qwen3ForCausalLM"],"model_type":"qwen3","num_hidden_layers":36,"hidden_size":2560,
         "intermediate_size":9728,"num_attention_heads":32,"num_key_value_heads":8,"head_dim":128,"vocab_size":151936,
         "max_position_embeddings":40960,"torch_dtype":"bfloat16","tie_word_embeddings":true,"rope_scaling":null,
         "sliding_window":null}
        """

    @Test func readsAConfig() throws {
        let spec = try #require(ModelSpec.parse(config: Data(Self.qwen.utf8)))
        #expect(spec.architecture == "Qwen3ForCausalLM" && spec.modelType == "qwen3")
        #expect(spec.layers == 36 && spec.hiddenSize == 2560 && spec.heads == 32 && spec.keyValueHeads == 8 && spec.headDimension == 128)
        #expect(spec.context == 40960 && spec.vocabulary == 151936 && spec.tiedEmbeddings)
        #expect(spec.ropeScaling == nil && spec.slidingWindow == nil && spec.quantization == nil)
        #expect(spec.precision == "BF16" && spec.engineLoads)
        // 2 (keys and values) × 36 layers × 8 heads × 128 × 2 bytes = 144 KiB a token.
        #expect(spec.cacheBytes(tokens: 1) == 147_456)
        let cache: Int64 = 147_456 * 32768
        #expect(spec.cacheBytes(tokens: 32768) == cache)
        // Qwen3-4B has 4.02B parameters; worked out from the sizes it comes close.
        let estimated = try #require(spec.parameterCount)
        #expect(abs(Double(estimated) - 4.02e9) / 4.02e9 < 0.05)
        #expect(spec.activeParameterCount == nil)
    }

    @Test func readsQuantizedAndMixtureOfExpertsConfigs() throws {
        let mlx = try #require(ModelSpec.parse(config: Data("""
            {"model_type":"qwen3","num_hidden_layers":36,"hidden_size":2560,"num_attention_heads":32,"vocab_size":151936,
             "quantization":{"group_size":64,"bits":4},"quantization_config":{"group_size":64,"bits":4}}
            """.utf8)))
        #expect(mlx.quantization == .init(method: "mlx", bits: 4, groupSize: 64))
        #expect(mlx.precision == "4-bit MLX, group 64" && !mlx.engineLoads)
        #expect(mlx.keyValueHeads == 32 && mlx.headDimension == 80)

        let fp8 = try #require(ModelSpec.parse(config: Data(#"{"quantization_config":{"quant_method":"fp8"}}"#.utf8)))
        #expect(fp8.precision == "8-bit FP8")
        let awq = try #require(ModelSpec.parse(config: Data(#"{"quantization_config":{"quant_method":"awq","bits":4,"group_size":128}}"#.utf8)))
        #expect(awq.precision == "4-bit AWQ, group 128")

        let moe = try #require(ModelSpec.parse(config: Data("""
            {"architectures":["Qwen3MoeForCausalLM"],"num_hidden_layers":48,"hidden_size":2048,"moe_intermediate_size":768,
             "intermediate_size":768,"num_attention_heads":32,"num_key_value_heads":4,"head_dim":128,"vocab_size":151936,
             "num_experts":128,"num_experts_per_tok":8,"max_position_embeddings":40960,
             "rope_scaling":{"rope_type":"yarn","factor":4.0}}
            """.utf8)))
        #expect(moe.experts == 128 && moe.expertsPerToken == 8)
        #expect(moe.ropeScaling?.kind == "yarn" && moe.ropeScaling?.factor == 4)
        let total = try #require(moe.parameterCount), active = try #require(moe.activeParameterCount)
        // Qwen3-30B-A3B: about 30B in all, 3B a token.
        #expect(total > 28_000_000_000 && total < 33_000_000_000)
        #expect(active > 2_500_000_000 && active < 4_000_000_000)

        let multimodal = try #require(ModelSpec.parse(config: Data("""
            {"architectures":["Gemma3ForConditionalGeneration"],"model_type":"gemma3",
             "text_config":{"model_type":"gemma3_text","num_hidden_layers":34,"hidden_size":2560,"sliding_window":1024}}
            """.utf8)))
        #expect(multimodal.modelType == "gemma3_text" && multimodal.layers == 34 && multimodal.slidingWindow == 1024)
        #expect(ModelSpec.parse(config: Data("[]".utf8)) == nil)
    }

    @Test func readsTheWeightsHeaders() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ModelSpecTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(Self.qwen.utf8).write(to: folder.appending(path: "config.json"))
        func write(_ name: String, header: String) throws {
            let json = Data(header.utf8)
            var length = UInt64(json.count).littleEndian
            var file = Data(bytes: &length, count: 8)
            file.append(json)
            file.append(Data(count: 16))
            try file.write(to: folder.appending(path: name))
        }
        try write("model-00001-of-00002.safetensors", header: """
            {"__metadata__":{"format":"pt"},"a":{"dtype":"BF16","shape":[1000,2000],"data_offsets":[0,0]}}
            """)
        try write("model-00002-of-00002.safetensors", header: """
            {"b":{"dtype":"BF16","shape":[10]},"c":{"dtype":"U32","shape":[4,5]}}
            """)
        let spec = try #require(ModelSpec.local(folder))
        #expect(spec.parameters == 2_000_030)
        #expect(spec.parameterCount == 2_000_030)
        #expect(spec.parameterTypes == ["BF16": 2_000_010, "U32": 20])
        #expect(ModelSpec.local(folder.appending(path: "none")) == nil)
    }

    @Test func tellsTheFormats() {
        #expect(ModelSpec.formats(["config.json", "model.safetensors", "q4.GGUF", "pytorch_model.bin"]) == ["safetensors", "GGUF", "PyTorch .bin"])
        #expect(ModelSpec.formats(["README.md"]).isEmpty)
        #expect(MemoryEstimate.weightBytes(parameters: 1_000_000_000, quantization: nil) == 2_000_000_000)
    }
}
