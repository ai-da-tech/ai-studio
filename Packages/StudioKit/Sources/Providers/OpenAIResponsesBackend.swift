import AgentKit
import CryptoKit
import Foundation

/// OpenAI through its Responses API — the one where a reasoning model keeps its reasoning between steps: each
/// turn's reasoning comes back encrypted (`store: false`, nothing kept on OpenAI's side) and is sent again with the
/// tool calls it led to, so GPT-5 doesn't think from scratch at every step as it does over Chat Completions.
public struct OpenAIResponsesBackend: ModelBackend {
    /// The `provider` of a reasoning item kept in the conversation, sent back to this API only.
    public static let provider = "openai-responses"

    public let apiKey: String?
    public let baseURL: URL
    let session: URLSession

    public init(apiKey: String?, baseURL: URL = URL(string: "https://api.openai.com/v1")!, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        let urlRequest = makeURLRequest(request)
        let session = session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var decoder = ResponsesStreamDecoder()
                    for try await event in ServerSentEvents.stream(urlRequest, session: session) {
                        for output in try decoder.consume(event) { continuation.yield(output) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func makeURLRequest(_ request: ModelRequest) -> URLRequest {
        var urlRequest = URLRequest(url: baseURL.appending(path: "responses"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        if let apiKey, !apiKey.isEmpty { urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
        urlRequest.httpBody = Self.body(for: request).json()
        return urlRequest
    }

    /// Reasoning models — GPT-5 and the o-series — take `reasoning` and give encrypted reasoning; others refuse both.
    static func reasons(_ model: String) -> Bool {
        model.hasPrefix("gpt-5") || model.hasPrefix("o1") || model.hasPrefix("o3") || model.hasPrefix("o4")
    }

    static func body(for request: ModelRequest) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "input": .array(request.messages.flatMap(items)),
            "stream": .bool(true),
            "store": .bool(false),
            "max_output_tokens": .number(Double(max(request.maxTokens, 16))),
        ]
        if !request.system.isEmpty {
            body["instructions"] = .string(request.system)
            // Requests with the same instructions go where their prefix is cached.
            body["prompt_cache_key"] = .string("ai-studio-" + OpenAICompatibleBackend.digest(request.system))
        }
        if reasons(request.model) {
            var reasoning: [String: JSONValue] = ["summary": .string("auto")]
            if let effort = request.effort, !effort.isEmpty { reasoning["effort"] = .string(effort) }
            body["reasoning"] = .object(reasoning)
            body["include"] = .array([.string("reasoning.encrypted_content")])
        }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { tool in
                .object(["type": .string("function"), "name": .string(tool.name), "description": .string(tool.description),
                         "parameters": tool.inputSchema])
            })
        }
        return .object(body)
    }

    /// One conversation turn as Responses input items, in the order they came: reasoning before the calls it led to.
    static func items(_ message: ModelMessage) -> [JSONValue] {
        switch message.role {
        case .user:
            var content: [JSONValue] = message.text.isEmpty ? [] : [.object(["type": .string("input_text"), "text": .string(message.text)])]
            for case .image(let image) in message.parts {
                content.append(.object(["type": .string("input_image"), "image_url": .string(image.dataURL)]))
            }
            return [.object(["role": .string("user"), "content": .array(content)])]
        case .assistant:
            var items: [JSONValue] = []
            var text = ""
            func flush() {
                guard !text.isEmpty else { return }
                items.append(.object(["role": .string("assistant"), "content": .string(text)]))
                text = ""
            }
            for part in message.parts {
                switch part {
                case .text(let said): text += said
                case .opaque(let provider, let item) where provider == Self.provider:
                    flush()
                    items.append(item)
                case .toolCall(let call):
                    flush()
                    items.append(.object([
                        "type": .string("function_call"), "call_id": .string(call.id), "name": .string(call.name),
                        "arguments": .string(String(decoding: call.arguments.json(), as: UTF8.self)),
                    ]))
                default: break
                }
            }
            flush()
            return items
        case .tool:
            return message.parts.compactMap { part in
                guard case .toolResult(let id, let result) = part else { return nil }
                return .object(["type": .string("function_call_output"), "call_id": .string(id), "output": .string(result.content)])
            }
        }
    }
}

/// Folds the Responses stream into `ModelEvent`s: text and the reasoning's summary as they come, tool calls as they
/// are written, and at the end the turn, its items in their order.
struct ResponsesStreamDecoder {
    private var items: [Int: MessagePart] = [:]
    private var calls: [Int: (id: String, name: String, arguments: String, told: Int)] = [:]

    mutating func consume(_ event: ServerSentEvent) throws -> [ModelEvent] {
        let json = try JSONValue(json: Data(event.data.utf8))
        switch json["type"]?.stringValue {
        case "response.output_text.delta":
            let delta = json["delta"]?.stringValue ?? ""
            return delta.isEmpty ? [] : [.text(delta)]
        case "response.reasoning_summary_text.delta":
            let delta = json["delta"]?.stringValue ?? ""
            return delta.isEmpty ? [] : [.thinking(delta)]
        case "response.output_item.added":
            guard let index = json["output_index"]?.intValue, let item = json["item"],
                  item["type"]?.stringValue == "function_call", let id = item["call_id"]?.stringValue else { return [] }
            let name = item["name"]?.stringValue ?? ""
            calls[index] = (id, name, item["arguments"]?.stringValue ?? "", 0)
            return [.toolCall(id: id, name: name, inputSoFar: 0)]
        case "response.function_call_arguments.delta":
            guard let index = json["output_index"]?.intValue, var call = calls[index] else { return [] }
            call.arguments += json["delta"]?.stringValue ?? ""
            defer { calls[index] = call }
            guard call.arguments.utf8.count - call.told >= 2_048 else { return [] }
            call.told = call.arguments.utf8.count
            return [.toolCall(id: call.id, name: call.name, inputSoFar: call.told)]
        case "response.output_item.done":
            guard let index = json["output_index"]?.intValue, let item = json["item"] else { return [] }
            switch item["type"]?.stringValue {
            case "reasoning":
                // Kept whole — its id, summary and encrypted content — to go back with what it led to.
                items[index] = .opaque(provider: OpenAIResponsesBackend.provider, block: item)
            case "message":
                let text = (item["content"]?.arrayValue ?? []).compactMap { $0["type"]?.stringValue == "output_text" ? $0["text"]?.stringValue : nil }.joined()
                if !text.isEmpty { items[index] = .text(text) }
            case "function_call":
                let name = item["name"]?.stringValue ?? ""
                let raw = item["arguments"]?.stringValue ?? calls[index]?.arguments ?? ""
                let arguments: JSONValue
                if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                    arguments = .object([:])
                } else if let parsed = try? JSONValue(json: Data(raw.utf8)) {
                    arguments = parsed
                } else {
                    throw ProviderError.invalidResponse("tool arguments for \(name) are not JSON")
                }
                items[index] = .toolCall(ToolCall(id: item["call_id"]?.stringValue ?? "call_\(index)", name: name, arguments: arguments))
            default:
                break
            }
            return []
        case "response.completed", "response.incomplete":
            let response = json["response"] ?? .null
            let parts = items.keys.sorted().compactMap { items[$0] }
            let hasCalls = parts.contains { if case .toolCall = $0 { true } else { false } }
            let stop: StopReason = switch response["incomplete_details"]?["reason"]?.stringValue {
            case "max_output_tokens": .maxTokens
            case "content_filter": .refusal
            default: hasCalls ? .toolUse : .endTurn
            }
            var usage: TokenUsage?
            if let counts = response["usage"], let input = counts["input_tokens"]?.intValue {
                usage = TokenUsage(input: input, output: counts["output_tokens"]?.intValue ?? 0,
                                   cached: counts["input_tokens_details"]?["cached_tokens"]?.intValue ?? 0)
            }
            return [.finished(ModelTurn(parts: parts, stopReason: stop, usage: usage))]
        case "response.failed":
            let error = json["response"]?["error"]
            throw ProviderError.api(type: error?["code"]?.stringValue ?? "server_error", message: error?["message"]?.stringValue ?? event.data)
        case "error":
            throw ProviderError.api(type: json["code"]?.stringValue ?? "error", message: json["message"]?.stringValue ?? event.data)
        default:
            return []
        }
    }
}
