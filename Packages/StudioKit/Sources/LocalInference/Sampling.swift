import AgentKit
import Foundation

/// How a model on this Mac picks its words, set for each model: what its card recommends — MiniCPM5 loops at a low
/// temperature with llama.cpp's own `min_p` of 0.05, gpt-oss wants a temperature of 1. A value left nil isn't sent,
/// and the engine's own default holds.
public struct Sampling: Codable, Sendable, Equatable {
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var minP: Double?
    /// Above 1 makes repeating what was just written less likely.
    public var repetitionPenalty: Double?
    public var presencePenalty: Double?
    /// The chat template's `enable_thinking`: nil leaves it to the model.
    public var thinking: Bool?

    public init(temperature: Double? = nil, topP: Double? = nil, topK: Int? = nil, minP: Double? = nil,
                repetitionPenalty: Double? = nil, presencePenalty: Double? = nil, thinking: Bool? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.repetitionPenalty = repetitionPenalty
        self.presencePenalty = presencePenalty
        self.thinking = thinking
    }

    public var isEmpty: Bool { self == Sampling() }

    /// The request's fields, as the engine reads them: llama.cpp names the repetition penalty `repeat_penalty`.
    public func body(for engine: EngineKind) -> [String: JSONValue] {
        var body: [String: JSONValue] = [:]
        if let temperature { body["temperature"] = .number(temperature) }
        if let topP { body["top_p"] = .number(topP) }
        if let topK { body["top_k"] = .number(Double(topK)) }
        if let minP { body["min_p"] = .number(minP) }
        if let repetitionPenalty { body[engine == .llamacpp ? "repeat_penalty" : "repetition_penalty"] = .number(repetitionPenalty) }
        if let presencePenalty { body["presence_penalty"] = .number(presencePenalty) }
        if let thinking { body["chat_template_kwargs"] = .object(["enable_thinking": .bool(thinking)]) }
        return body
    }

    // MARK: Kept for each model

    static func key(_ engine: EngineKind, _ model: String) -> String { "sampling.\(engine.rawValue).\(model)" }

    public static func stored(_ engine: EngineKind, model: String, in defaults: UserDefaults = .standard) -> Sampling {
        guard let data = defaults.data(forKey: key(engine, model)), let sampling = try? JSONDecoder().decode(Sampling.self, from: data) else {
            return recommended(for: model) ?? Sampling()
        }
        return sampling
    }

    public static func store(_ sampling: Sampling, _ engine: EngineKind, model: String, in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(sampling) { defaults.set(data, forKey: key(engine, model)) }
    }

    /// What a model's card recommends, for models AI Studio suggests: used until the model's own are set.
    public static func recommended(for model: String) -> Sampling? {
        let name = model.lowercased()
        if name.contains("minicpm5") { return Sampling(temperature: 1.0, topP: 0.95, minP: 0, repetitionPenalty: 1.05) }
        if name.contains("gpt-oss") { return Sampling(temperature: 1.0, topP: 1.0) }
        if name.contains("qwen3-coder") { return Sampling(temperature: 0.7, topP: 0.8, topK: 20, repetitionPenalty: 1.05) }
        return nil
    }
}
