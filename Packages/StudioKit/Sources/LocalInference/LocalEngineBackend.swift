import AgentKit
import Foundation
import Providers

/// A GGUF model served on demand by llama.cpp over loopback.
public struct LocalEngineBackend: ModelBackend {
    public let contextLength: Int?

    private var instance: LocalEngine?
    private let suggestion: Bool
    private let fixed: EngineSettings?

    private let samplingOverride: Sampling?

    public init(settings: EngineSettings, sampling: Sampling? = nil) {
        samplingOverride = sampling
        fixed = settings
        contextLength = settings.contextLength
        suggestion = false
    }

    init(settings: EngineSettings, sampling: Sampling, instance: LocalEngine) {
        self.init(settings: settings, sampling: sampling)
        self.instance = instance
    }

    public init(contextLength: Int?, suggestion: Bool = false) {
        self.suggestion = suggestion
        fixed = nil
        samplingOverride = nil
        self.contextLength = contextLength
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        // llama.cpp's models come quantized.
        let settings = fixed ?? EngineSettings(model: request.model, contextLength: contextLength)
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    let engine = instance ?? LocalEngine.llama
                    try await engine.acquire(suggestion: suggestion ? settings : nil)
                    defer { engine.release() }
                    let endpoint = try await engine.load(settings)
                    try Task.checkCancellation()
                    // The model's sampling, as set in Local Models or as its card recommends.
                    let sampling = samplingOverride ?? Sampling.stored(model: request.model)
                    let backend = OpenAICompatibleBackend(server: .init(baseURL: endpoint.baseURL), extra: sampling.body())
                    // The server names its one model its own way.
                    // The effort too: gpt-oss and other thinking models read `reasoning_effort`.
                    let named = ModelRequest(model: endpoint.model, system: request.system, messages: request.messages,
                                             tools: request.tools, maxTokens: request.maxTokens, effort: request.effort)
                    for try await event in backend.stream(named) {
                        if case .finished(let turn) = event, let usage = turn.usage {
                            engine.lastContextTokens = usage.input + usage.output
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// How a model does what agents need, measured: how soon it answers, how fast it writes, and whether it calls a tool
/// when it should. For any backend, local or not.
public struct ModelCheck: Sendable, Equatable {
    /// From the request to the first text.
    public let firstTextSeconds: Double
    /// Output tokens per second once writing; estimated from the text when the server doesn't count.
    public let tokensPerSecond: Double?
    public let callsTools: Bool
    /// What it wrote, for a look.
    public let sample: String

    public var validJSON: Bool? = nil

    static func validTool(_ calls: [ToolCall]) -> Bool {
        guard calls.count == 1, let call = calls.first, call.name == "get_weather",
              let fields = call.arguments.objectValue, fields.count == 1,
              let city = fields["city"]?.stringValue else { return false }
        return city.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "paris"
    }

    static func validObject(_ text: String) -> Bool {
        guard let json = try? JSONValue(json: Data(text.utf8)) else { return false }
        return json == .object(["city": .string("Paris"), "count": .number(2)])
    }

    /// Two short requests: one to write, one that needs a tool.
    public static func run(_ backend: any ModelBackend, model: String,
                           prompt: String = "Describe the sea in three sentences.", checkJSON: Bool = false) async throws -> ModelCheck {
        let clock = ContinuousClock()
        let start = clock.now
        var firstText: ContinuousClock.Instant?
        var text = ""
        var usage: TokenUsage?
        let writing = ModelRequest(model: model, system: "Answer briefly.", messages: [.user(prompt)],
                                   tools: [], maxTokens: 200)
        for try await event in backend.stream(writing) {
            switch event {
            case .text(let chunk):
                if firstText == nil, !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { firstText = clock.now }
                text += chunk
            case .thinking, .toolCall:
                break
            case .finished(let turn):
                usage = turn.usage
                if text.isEmpty { text = ModelMessage(role: .assistant, parts: turn.parts).text }
            }
        }
        let end = clock.now
        let first = firstText ?? end
        // Counted by the server, the tokens include a thinking model's reasoning, written before its first words:
        // they are timed from the request. Estimated from the text, from the first words.
        let writingSeconds = Self.seconds(end - (usage == nil ? first : start))
        let tokens = usage?.output ?? max(1, text.count / 4)
        let speed = writingSeconds > 0.05 ? Double(tokens) / writingSeconds : nil

        let weather = ToolSpec(name: "get_weather", description: "The current weather in a city.",
                               inputSchema: .object(["type": .string("object"),
                                                     "properties": .object(["city": .object(["type": .string("string")])]),
                                                     "required": .array([.string("city")])]),
                               risk: .read)
        let asking = ModelRequest(model: model, system: "Use the tools you have to answer.", messages: [.user("What is the weather in Paris right now?")],
                                  tools: [weather], maxTokens: 300)
        var calls = false
        for try await event in backend.stream(asking) {
            if case .finished(let turn) = event { calls = turn.stopReason != .maxTokens && validTool(turn.toolCalls) }
        }
        var valid: Bool?
        if checkJSON {
            let request = ModelRequest(model: model, system: "Only return JSON.",
                messages: [.user("Return one JSON object with exactly two fields: city (string Paris) and count (number 2).")],
                tools: [], maxTokens: 300)
            valid = false
            var body = ""
            for try await event in backend.stream(request) {
                try Task.checkCancellation()
                switch event {
                case .text(let chunk): body += chunk
                case .finished(let turn):
                    if body.isEmpty { body = ModelMessage(role: .assistant, parts: turn.parts).text }
                    valid = turn.stopReason != .maxTokens && turn.toolCalls.isEmpty && validObject(body)
                default: break
                }
            }
        }
        return ModelCheck(firstTextSeconds: seconds(first - start), tokensPerSecond: speed, callsTools: calls,
                          sample: text.trimmingCharacters(in: .whitespacesAndNewlines), validJSON: valid)
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
