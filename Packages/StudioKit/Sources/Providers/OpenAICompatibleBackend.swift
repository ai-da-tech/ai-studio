import AgentKit
import CryptoKit
import Foundation

/// Any server that speaks OpenAI's streamed Chat Completions: OpenAI itself, DeepSeek, OpenRouter,
/// and local servers such as Ollama and LM Studio.
public struct OpenAICompatibleBackend: ModelBackend {
    /// OpenAI's own and OpenRouter's models take pictures, as the user's do; DeepSeek's and those on this Mac don't.
    public var seesImages: Bool { server == .openAI || server == .openRouter }
    /// How a server names the output limit: OpenAI's current models want `max_completion_tokens`,
    /// most other servers still read `max_tokens`.
    public enum OutputLimitField: String, Sendable {
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
    }

    public struct Server: Sendable, Equatable {
        public var baseURL: URL
        public var outputLimitField: OutputLimitField

        /// Asks for the turn's token counts in the last chunk; servers that reject the option leave it off.
        public var reportsUsage = true

        public init(baseURL: URL, outputLimitField: OutputLimitField = .maxTokens, reportsUsage: Bool = true) {
            self.reportsUsage = reportsUsage
            self.baseURL = baseURL
            self.outputLimitField = outputLimitField
        }

        public static let openAI = Server(baseURL: URL(string: "https://api.openai.com/v1")!, outputLimitField: .maxCompletionTokens)
        public static let deepSeek = Server(baseURL: URL(string: "https://api.deepseek.com/v1")!)
        public static let openRouter = Server(baseURL: URL(string: "https://openrouter.ai/api/v1")!)
        public static let ollama = Server(baseURL: URL(string: "http://localhost:11434/v1")!)
        public static let lmStudio = Server(baseURL: URL(string: "http://localhost:1234/v1")!, reportsUsage: false)
    }

    public let server: Server
    /// Local servers need none.
    public let apiKey: String?
    /// Fields added to every request: a local model's sampling, say.
    public let extra: [String: JSONValue]
    let session: URLSession

    public init(server: Server, apiKey: String? = nil, extra: [String: JSONValue] = [:], session: URLSession = .shared) {
        self.server = server
        self.apiKey = apiKey
        self.extra = extra
        self.session = session
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        let urlRequest = makeURLRequest(request)
        let session = session
        let host = server.baseURL.host()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var decoder = OpenAIStreamDecoder(host: host)
                    for try await event in ServerSentEvents.stream(urlRequest, session: session) {
                        for output in try decoder.consume(event) { continuation.yield(output) }
                    }
                    // Some servers close the stream without `[DONE]`.
                    for output in try decoder.finish() { continuation.yield(output) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func makeURLRequest(_ request: ModelRequest) -> URLRequest {
        var urlRequest = URLRequest(url: server.baseURL.appending(path: "chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        if let apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization")
        }
        var body = Self.body(for: request, outputLimitField: server.outputLimitField, reportsUsage: server.reportsUsage,
                             host: server.baseURL.host())
        if !extra.isEmpty, case .object(var fields) = body {
            fields.merge(extra) { _, added in added }
            body = .object(fields)
        }
        urlRequest.httpBody = body.json()
        return urlRequest
    }

    /// `host`: the server's, so reasoning it sent comes back to it alone and the cache fields fit it.
    static func body(for request: ModelRequest, outputLimitField: OutputLimitField, reportsUsage: Bool = false,
                     host: String? = nil) -> JSONValue {
        var messages: [JSONValue] = []
        if !request.system.isEmpty {
            messages.append(.object(["role": .string("system"), "content": .string(request.system)]))
        }
        messages += request.messages.flatMap { Self.messages($0, host: host) }
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "stream": .bool(true),
            "messages": .array(messages),
            outputLimitField.rawValue: .number(Double(request.maxTokens))
        ]
        if reportsUsage { body["stream_options"] = .object(["include_usage": .bool(true)]) }
        // The prompt cache. OpenRouter caches Claude only when asked: a top-level mark lets it place the breakpoint
        // itself. OpenAI routes requests with one key to the machines that have their prefix cached.
        if host == "openrouter.ai", request.model.hasPrefix("anthropic/") {
            body["cache_control"] = .object(["type": .string("ephemeral")])
        }
        if host == "api.openai.com", !request.system.isEmpty {
            body["prompt_cache_key"] = .string("ai-studio-" + Self.digest(request.system))
        }
        // OpenAI, DeepSeek, OpenRouter, Ollama and LM Studio all read it here; the levels are the model's.
        if let effort = request.effort, !effort.isEmpty { body["reasoning_effort"] = .string(effort) }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { tool in
                .object([
                    "type": .string("function"),
                    "function": .object(["name": .string(tool.name), "description": .string(tool.description), "parameters": tool.inputSchema])
                ])
            })
        }
        return .object(body)
    }

    /// A short stable name for a text, for a cache key.
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// One conversation turn as Chat Completions messages: a tool turn becomes one `tool` message per result.
    /// Reasoning goes back in the field it came in, to the server it came from (`host`): DeepSeek wants every earlier
    /// turn's back once tools are in play, OpenRouter keeps a model's reasoning across tool calls with it.
    static func messages(_ message: ModelMessage, host: String? = nil) -> [JSONValue] {
        switch message.role {
        case .user:
            let images = message.parts.compactMap { if case .image(let image) = $0 { image } else { nil } }
            guard !images.isEmpty else { return [.object(["role": .string("user"), "content": .string(message.text)])] }
            // With pictures, the content is a list of parts: the text, then each image as a data URL.
            let parts: [JSONValue] = (message.text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(message.text)])])
                + images.map { .object(["type": .string("image_url"), "image_url": .object(["url": .string($0.dataURL)])]) }
            return [.object(["role": .string("user"), "content": .array(parts)])]
        case .assistant:
            let calls = message.parts.compactMap { part -> JSONValue? in
                guard case .toolCall(let call) = part else { return nil }
                return .object([
                    "id": .string(call.id),
                    "type": .string("function"),
                    "function": .object(["name": .string(call.name), "arguments": .string(String(decoding: call.arguments.json(), as: UTF8.self))])
                ])
            }
            // Content may be null only beside tool calls: a turn with neither (a reasoning turn cut off, a refused one
            // whose calls were taken out, a Claude turn of thinking only) goes as empty text, which servers take.
            var assistant: [String: JSONValue] = ["role": .string("assistant"),
                                                  "content": message.text.isEmpty && !calls.isEmpty ? .null : .string(message.text)]
            if !calls.isEmpty { assistant["tool_calls"] = .array(calls) }
            for part in message.parts {
                guard case .opaque(MessagePart.reasoningProvider, let block) = part, let host, block["server"]?.stringValue == host,
                      let field = block["field"]?.stringValue, let text = block["text"]?.stringValue, !text.isEmpty else { continue }
                assistant[field] = .string(text)
            }
            return [.object(assistant)]
        case .tool:
            let results: [JSONValue] = message.parts.compactMap { part in
                guard case .toolResult(let callID, let result) = part else { return nil }
                return .object(["role": .string("tool"), "tool_call_id": .string(callID), "content": .string(result.content)])
            }
            // A tool message is text only: its pictures follow in a user message, as the user's own would.
            let images = message.parts.flatMap { part -> [ImagePart] in
                if case .toolResult(_, let result) = part { result.images } else { [] }
            }
            guard !images.isEmpty else { return results }
            let parts: [JSONValue] = [.object(["type": .string("text"), "text": .string("The pictures the tool results above gave:")])]
                + images.map { .object(["type": .string("image_url"), "image_url": .object(["url": .string($0.dataURL)])]) }
            return results + [.object(["role": .string("user"), "content": .array(parts)])]
        }
    }
}

/// Folds Chat Completions chunks into `ModelEvent`s. Tool calls arrive in pieces keyed by index.
struct OpenAIStreamDecoder {
    /// The server, named in the reasoning kept so it goes back there only.
    var host: String?
    private var text = ""
    private var reasoning = ""
    private var reasoningField = "reasoning_content"
    private var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    /// How much of each call's arguments was last told.
    private var told: [Int: Int] = [:]
    private var stopReason: StopReason = .endTurn
    private var refused = false
    private var isFinished = false
    /// Whether the stream said how the turn ended (`finish_reason`) or that it is done (`[DONE]`): a stream closed
    /// with neither was cut off, not finished.
    private var ended = false
    /// The slot of the tool call pieces without an `index` go to, as some servers send them.
    private var lastCall: Int?
    private var usage: TokenUsage?
    /// Thinking some servers leave in the answer itself, between `<think>` tags.
    private var tags = ThinkTags()

    mutating func consume(_ event: ServerSentEvent) throws -> [ModelEvent] {
        if event.data == "[DONE]" {
            ended = true
            return try finish()
        }
        let json = try JSONValue(json: Data(event.data.utf8))
        if let error = json["error"], error != .null {
            let message = error["message"]?.stringValue ?? event.data
            // OpenRouter's error in the stream has a `code` and no `type`: an HTTP status, or a word such as
            // server_error — told as such, so an upstream hiccup is asked again.
            if let type = error["type"]?.stringValue { throw ProviderError.api(type: type, message: message) }
            if let status = error["code"]?.intValue { throw ProviderError.http(status: status, message: message, retryAfter: nil) }
            throw ProviderError.api(type: error["code"]?.stringValue ?? "error", message: message)
        }
        // With include_usage the counts come in a last chunk of their own.
        if let counts = json["usage"], let input = counts["prompt_tokens"]?.intValue {
            // What the prompt cache served: OpenAI's prompt_tokens_details, DeepSeek's prompt_cache_hit_tokens.
            let cached = counts["prompt_tokens_details"]?["cached_tokens"]?.intValue ?? counts["prompt_cache_hit_tokens"]?.intValue ?? 0
            usage = TokenUsage(input: input, output: counts["completion_tokens"]?.intValue ?? 0, cached: cached)
        }
        guard let choice = json["choices"]?.arrayValue?.first else { return [] }
        var events: [ModelEvent] = []
        // Reasoning as DeepSeek and llama.cpp send it (`reasoning_content`), or OpenRouter, Ollama and LM Studio
        // (`reasoning`): shown as thinking, not part of the answer.
        for field in ["reasoning_content", "reasoning"] {
            guard let fragment = choice["delta"]?[field]?.stringValue, !fragment.isEmpty else { continue }
            reasoning += fragment
            reasoningField = field
            events.append(.thinking(fragment))
            break
        }
        if let fragment = choice["delta"]?["content"]?.stringValue, !fragment.isEmpty {
            for event in tags.split(fragment) {
                if case .text(let shown) = event { text += shown }
                events.append(event)
            }
        }
        // OpenAI's refusal comes in a field of its own: shown as the answer, and the turn ends refused.
        if let fragment = choice["delta"]?["refusal"]?.stringValue, !fragment.isEmpty {
            refused = true
            text += fragment
            events.append(.text(fragment))
        }
        for piece in choice["delta"]?["tool_calls"]?.arrayValue ?? [] {
            // Without an `index`, a piece with a new id starts a call of its own; the others go on the last one.
            let index: Int
            if let given = piece["index"]?.intValue {
                index = given
            } else if let id = piece["id"]?.stringValue, !id.isEmpty, let last = lastCall, let current = calls[last], !current.id.isEmpty, current.id != id {
                index = (calls.keys.max() ?? -1) + 1
            } else {
                index = lastCall ?? 0
            }
            lastCall = index
            var call = calls[index] ?? (id: "", name: "", arguments: "")
            if let id = piece["id"]?.stringValue, !id.isEmpty { call.id = id }
            // Some servers send the name again with every piece: it is taken once, not run together.
            if let name = piece["function"]?["name"]?.stringValue, name != call.name { call.name += name }
            if let arguments = piece["function"]?["arguments"]?.stringValue { call.arguments += arguments }
            calls[index] = call
            // Told when its id and name have come, then every couple of kilobytes of its arguments.
            if !call.id.isEmpty, !call.name.isEmpty, told[index] == nil || call.arguments.utf8.count - told[index]! >= 2_048 {
                told[index] = call.arguments.utf8.count
                events.append(.toolCall(id: call.id, name: call.name, inputSoFar: call.arguments.utf8.count))
            }
        }
        if let reason = choice["finish_reason"]?.stringValue {
            ended = true
            stopReason = switch reason {
            case "tool_calls", "function_call": .toolUse
            case "length": .maxTokens
            case "content_filter": .refusal
            default: refused ? .refusal : .endTurn
            }
        }
        return events
    }

    /// The whole turn, once: at `[DONE]` or when the stream ends. A stream that closed without a finish reason or
    /// `[DONE]` was cut off — a proxy's timeout, a server that fell over — and its turn is asked again.
    mutating func finish() throws -> [ModelEvent] {
        guard !isFinished else { return [] }
        // A refusal is whole as it is: some servers end it without a reason.
        guard ended || refused else { throw AgentError.incompleteTurn }
        isFinished = true
        let held = tags.flush()
        for case .text(let shown) in held { text += shown }
        var parts: [MessagePart] = text.isEmpty ? [] : [.text(text)]
        if !reasoning.isEmpty, let host {
            parts.insert(.opaque(provider: MessagePart.reasoningProvider, block: .object([
                "field": .string(reasoningField), "text": .string(reasoning), "server": .string(host),
            ])), at: 0)
        }
        for index in calls.keys.sorted() {
            let call = calls[index]!
            let arguments: JSONValue
            if call.arguments.trimmingCharacters(in: .whitespaces).isEmpty {
                arguments = .object([:])
            } else {
                do {
                    arguments = try JSONValue(json: Data(call.arguments.utf8))
                } catch {
                    // A call cut off by the output limit is reported as such; the runtime will not run it.
                    if stopReason == .maxTokens { arguments = .object([:]) } else {
                        throw ProviderError.invalidResponse("tool arguments for \(call.name) are not JSON")
                    }
                }
            }
            // Some local servers leave the id out; the conversation still needs one to pair the result.
            let id = call.id.isEmpty ? "call_\(index)" : call.id
            parts.append(.toolCall(ToolCall(id: id, name: call.name, arguments: arguments)))
        }
        // A server that ends without a finish reason still ends a refused turn refused.
        let stop = refused && stopReason == .endTurn ? .refusal : stopReason
        return held + [.finished(ModelTurn(parts: parts, stopReason: stop, usage: usage))]
    }
}

/// Splits thinking a model writes into its answer — `<think>…</think>` (Qwen, DeepSeek-R1 and others on LM Studio,
/// Ollama or a local engine) or `<thought>…</thought>` — at the start of the answer, from the answer, as it
/// streams: a tag cut across chunks is held back until it is whole.
struct ThinkTags {
    private static let tags = [("<think>", "</think>"), ("<thought>", "</thought>")]
    private var pending = ""
    private var decided = false
    private var closing: String?

    mutating func split(_ fragment: String) -> [ModelEvent] {
        pending += fragment
        var events: [ModelEvent] = []
        while !pending.isEmpty {
            if !decided {
                let start = pending.drop { $0.isWhitespace }
                if let tag = Self.tags.first(where: { start.hasPrefix($0.0) }) {
                    decided = true
                    closing = tag.1
                    pending = String(start.dropFirst(tag.0.count))
                    continue
                }
                // Still possibly the start of a tag: wait for more.
                if Self.tags.contains(where: { $0.0.hasPrefix(start) }) { break }
                decided = true
                continue
            }
            if let closing {
                if let end = pending.range(of: closing) {
                    let thought = String(pending[..<end.lowerBound])
                    if !thought.isEmpty { events.append(.thinking(thought)) }
                    pending = String(pending[end.upperBound...].drop { $0.isNewline })
                    self.closing = nil
                    continue
                }
                // All but what could be the start of the closing tag.
                let keep = (1..<closing.count).reversed().first { pending.hasSuffix(closing.prefix($0)) } ?? 0
                let thought = String(pending.dropLast(keep))
                if !thought.isEmpty { events.append(.thinking(thought)) }
                pending = String(pending.suffix(keep))
                break
            }
            events.append(.text(pending))
            pending = ""
        }
        return events
    }

    /// What was held back when the answer ends.
    mutating func flush() -> [ModelEvent] {
        defer { pending = "" }
        guard !pending.isEmpty else { return [] }
        return [closing != nil ? .thinking(pending) : .text(pending)]
    }
}
