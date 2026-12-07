import Foundation

/// What a model is, from its `config.json` and its weights: the architecture and its sizes, the context it was
/// trained for, how its weights are stored (16-bit, or quantized for MLX, AWQ, GPTQ…), how many parameters they
/// hold, and from that what it needs of memory — the weights at a quantization, and the cache a context fills.
public struct ModelSpec: Sendable, Equatable {
    /// How the weights were quantized before they were shared, if they were.
    public struct Quantization: Sendable, Equatable {
        /// `mlx`, `awq`, `gptq`, `fp8`, `bitsandbytes`, `compressed-tensors`…
        public var method: String
        public var bits: Int?
        public var groupSize: Int?
    }

    /// `Qwen3ForCausalLM`.
    public var architecture: String?
    /// `qwen3`.
    public var modelType: String?
    public var layers: Int?
    public var hiddenSize: Int?
    public var intermediateSize: Int?
    public var heads: Int?
    /// Fewer than `heads` when heads share their keys and values (grouped-query attention).
    public var keyValueHeads: Int?
    public var headDimension: Int?
    public var vocabulary: Int?
    /// The context it was trained for, in tokens.
    public var context: Int?
    /// How far RoPE scaling (YaRN and the like) stretches the context, when the config sets it.
    public var ropeScaling: (kind: String, factor: Double)? {
        get { ropeKind.flatMap { kind in ropeFactor.map { (kind, $0) } } }
        set { ropeKind = newValue?.kind; ropeFactor = newValue?.factor }
    }
    var ropeKind: String?
    var ropeFactor: Double?
    public var slidingWindow: Int?
    /// Mixture of experts: how many there are, and how many each token goes through.
    public var experts: Int?
    public var expertsPerToken: Int?
    /// `bfloat16`, `float16`…
    public var dtype: String?
    public var quantization: Quantization?
    public var tiedEmbeddings = false

    /// From safetensors' headers: the parameters, exactly, and how many are of each type (`BF16`, `U32`…).
    public var parameters: Int64?
    public var parameterTypes: [String: Int64] = [:]

    public init() {}

    /// Reads a `config.json`; models whose text model sits inside (`text_config`, as multimodal ones have) are
    /// read from there.
    public static func parse(config data: Data) -> ModelSpec? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var spec = ModelSpec()
        let text = root["text_config"] as? [String: Any] ?? [:]
        func value(_ keys: String...) -> Any? {
            for key in keys {
                if let found = text[key] ?? root[key], !(found is NSNull) { return found }
            }
            return nil
        }
        func int(_ keys: String...) -> Int? {
            for key in keys { if let number = (text[key] ?? root[key]) as? NSNumber { return number.intValue } }
            return nil
        }
        spec.architecture = (root["architectures"] as? [String])?.first
        spec.modelType = (text["model_type"] ?? root["model_type"]) as? String
        spec.layers = int("num_hidden_layers", "n_layer", "num_layers")
        spec.hiddenSize = int("hidden_size", "n_embd", "d_model")
        spec.intermediateSize = int("intermediate_size", "ffn_hidden_size")
        spec.heads = int("num_attention_heads", "n_head")
        spec.keyValueHeads = int("num_key_value_heads", "num_kv_heads") ?? spec.heads
        spec.headDimension = int("head_dim") ?? {
            guard let hidden = spec.hiddenSize, let heads = spec.heads, heads > 0 else { return nil }
            return hidden / heads
        }()
        spec.vocabulary = int("vocab_size")
        spec.context = int("max_position_embeddings", "n_positions", "max_sequence_length", "seq_length")
        if let rope = value("rope_scaling") as? [String: Any], let factor = (rope["factor"] as? NSNumber)?.doubleValue, factor > 1 {
            spec.ropeKind = (rope["rope_type"] ?? rope["type"]) as? String ?? "rope"
            spec.ropeFactor = factor
        }
        spec.slidingWindow = int("sliding_window")
        spec.experts = int("num_experts", "num_local_experts", "n_routed_experts")
        spec.expertsPerToken = int("num_experts_per_tok", "num_experts_per_token", "moe_topk")
        spec.dtype = (value("torch_dtype", "dtype") as? String)
        spec.tiedEmbeddings = (value("tie_word_embeddings") as? Bool) ?? false
        if let mlx = (root["quantization"] ?? root["quantization_config"]) as? [String: Any], root["quantization"] != nil {
            spec.quantization = Quantization(method: "mlx", bits: (mlx["bits"] as? NSNumber)?.intValue, groupSize: (mlx["group_size"] as? NSNumber)?.intValue)
        } else if let config = root["quantization_config"] as? [String: Any] {
            var method = (config["quant_method"] as? String) ?? "quantized"
            var bits = (config["bits"] as? NSNumber)?.intValue
            if (config["load_in_4bit"] as? Bool) == true { method = "bitsandbytes"; bits = 4 }
            if (config["load_in_8bit"] as? Bool) == true { method = "bitsandbytes"; bits = 8 }
            if method == "fp8" { bits = 8 }
            spec.quantization = Quantization(method: method, bits: bits, groupSize: (config["group_size"] as? NSNumber)?.intValue)
        }
        return spec
    }

    /// Bytes the cache of keys and values takes for `tokens` of context, 16-bit per value as engines keep it.
    public func cacheBytes(tokens: Int, bytesPerValue: Double = 2) -> Int64? {
        guard let layers, let keyValueHeads, let headDimension, tokens > 0 else { return nil }
        let window = slidingWindow.map { min($0, tokens) } ?? tokens
        return Int64(2 * Double(layers) * Double(keyValueHeads) * Double(headDimension) * Double(window) * bytesPerValue)
    }

    /// The parameters: from the weights' headers when read, else worked out from the sizes in the config. Quantized
    /// weights pack several parameters into one number, so for them it is the config's sizes that tell.
    public var parameterCount: Int64? {
        if let parameters, quantization == nil { return parameters }
        guard let layers, let hidden = hiddenSize, let vocabulary else { return nil }
        let heads = Double(self.heads ?? 1), kv = Double(keyValueHeads ?? self.heads ?? 1)
        let head = Double(headDimension ?? hidden / max(1, Int(heads)))
        let attention = Double(hidden) * head * (2 * heads + 2 * kv)
        let feedForward = 3 * Double(hidden) * Double(intermediateSize ?? 4 * hidden) * Double(max(1, experts ?? 1))
        let embeddings = Double(vocabulary) * Double(hidden) * (tiedEmbeddings ? 1 : 2)
        return Int64(Double(layers) * (attention + feedForward) + embeddings)
    }

    /// The parameters a token goes through: fewer than all of them in a mixture of experts.
    public var activeParameterCount: Int64? {
        guard let experts, experts > 1, let perToken = expertsPerToken, let total = parameterCount,
              let layers, let hidden = hiddenSize, let intermediate = intermediateSize else { return nil }
        let expertWeights = Double(layers) * 3 * Double(hidden) * Double(intermediate)
        return Int64(Double(total) - expertWeights * Double(experts - perToken))
    }

    /// Whether the engine on this Mac (mistral.rs, which quantizes 16-bit safetensors as it loads them) can load it.
    public var engineLoads: Bool { quantization == nil }

    /// "4-bit MLX, group 64", "BF16", "8-bit FP8".
    public var precision: String? {
        if let quantization {
            let bits = quantization.bits.map { "\($0)-bit " } ?? ""
            let group = quantization.groupSize.map { ", group \($0)" } ?? ""
            return bits + quantization.method.uppercased() + group
        }
        return dtype.map { dtype in
            switch dtype.lowercased() {
            case "bfloat16": "BF16"
            case "float16": "FP16"
            case "float32": "FP32"
            default: dtype
            }
        }
    }

    // MARK: Safetensors

    /// Reads the headers of the `.safetensors` files in `folder` (a few kilobytes each, never the weights): the
    /// parameters each holds and of which type.
    public mutating func readWeights(in folder: URL) {
        let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension == "safetensors" }
        var total: Int64 = 0
        var types: [String: Int64] = [:]
        for file in files {
            guard let header = Self.safetensorsHeader(file) else { continue }
            for (name, entry) in header where name != "__metadata__" {
                guard let entry = entry as? [String: Any], let shape = entry["shape"] as? [NSNumber] else { continue }
                let count = shape.reduce(Int64(1)) { $0 * $1.int64Value }
                total += count
                types[(entry["dtype"] as? String) ?? "?", default: 0] += count
            }
        }
        if total > 0 {
            parameters = total
            parameterTypes = types
        }
    }

    static func safetensorsHeader(_ file: URL) -> [String: Any]? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else { return nil }
        let length = prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard length > 0, length < 100_000_000, let json = try? handle.read(upToCount: Int(length)) else { return nil }
        return try? JSONSerialization.jsonObject(with: json) as? [String: Any]
    }

    /// A local model's spec: its `config.json` wherever it sits in the folder, and its weights' headers.
    public static func local(_ folder: URL) -> ModelSpec? {
        let configs = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.lastPathComponent == "config.json" }
            .sorted { $0.path.count < $1.path.count }
        guard let config = configs.first, let data = try? Data(contentsOf: config), var spec = parse(config: data) else { return nil }
        spec.readWeights(in: config.deletingLastPathComponent())
        return spec
    }

    /// How the weights are stored, from the repository's file names: safetensors, GGUF, PyTorch's .bin.
    public static func formats(_ paths: [String]) -> [String] {
        var formats: [String] = []
        if paths.contains(where: { $0.hasSuffix(".safetensors") }) { formats.append("safetensors") }
        if paths.contains(where: { $0.lowercased().hasSuffix(".gguf") }) { formats.append("GGUF") }
        if paths.contains(where: { $0.hasSuffix(".bin") && $0.contains("pytorch_model") }) { formats.append("PyTorch .bin") }
        if paths.contains(where: { $0.hasSuffix(".onnx") }) { formats.append("ONNX") }
        return formats
    }
}

extension MemoryEstimate {
    /// The weights alone of `parameters` at the engine's `--quant` (nil: 16-bit), without the cache and buffers.
    public static func weightBytes(parameters count: Int64, quantization: String?) -> Int64 {
        bytes(parameters: count, quantization: quantization) - 1_500_000_000
    }
}
