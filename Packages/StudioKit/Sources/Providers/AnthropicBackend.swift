import AgentKit
import Foundation

/// The Claude API's Messages endpoint, streamed. Thinking and other Claude-only blocks travel through the
/// conversation as `.opaque` parts and go back unchanged, which tool loops on current models require.
public struct AnthropicBackend: ModelBackend {
    public var seesImages: Bool { true }
    public static let defaultModel = "claude-opus-5-5"
    static let apiVersion = "2026-10-21"
    static let provider = "anthropic"
    /// Models that take server-side fallbacks: when a safety classifier declines, the API retries on another model.
    static let fallbackModels: Set<String> = ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"]
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    public let apiKey: String
    public let baseURL: URL
    let session: URLSession

    public init(apiKey: String, baseURL: URL = URL(string: "https://api.anthropic.com")!, session: URLSession = .shared) {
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
                    var decoder = AnthropicStreamDecoder()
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
        var urlRequest = URLRequest(url: baseURL.appending(path: "v1/messages"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if Self.fallbackModels.contains(request.model) {
            urlRequest.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        }
        urlRequest.httpBody = Self.body(for: request).json()
        return urlRequest
    }

    static func body(for request: ModelRequest) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "max_tokens": .number(Double(request.maxTokens)),
            "stream": .bool(true),
            // Without tools on offer, earlier calls go as text: Claude refuses tool blocks in a request without tools.
            "messages": .array(cached(messages(request.tools.isEmpty ? request.messages.map(\.withToolsAsText) : request.messages)))
        ]
        // The prompt cache: the instructions (and the tools before them) are the same bytes for the whole
        // conversation, so a mark on them is read back by every step; the mark on the last message lets the next
        // step read the whole history up to it, paying full price only for what it adds.
        if !request.system.isEmpty {
            body["system"] = .array([.object(["type": .string("text"), "text": .string(request.system), "cache_control": cacheMark])])
        }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { tool in
                .object(["name": .string(tool.name), "description": .string(tool.description), "input_schema": tool.inputSchema])
            })
        }
        if fallbackModels.contains(request.model) { body["fallbacks"] = .string("default") }
        if let effort = effort(request.effort, for: request.model) { body["output_config"] = .object(["effort": .string(effort)]) }
        // Adaptive thinking, its summary shown: Claude 5 thinks by default but sends its thinking empty unless asked;
        // Opus and Sonnet 4.6 to 4.8 think only when asked. Older models get no thinking field, which they'd refuse.
        if thinksAdaptively(request.model) {
            body["thinking"] = .object(["type": .string("adaptive"), "display": .string("summarized")])
        }
        return .object(body)
    }

    /// The effort a model takes: none for models without it (Haiku and Sonnet 4.5, Opus 4.1, Claude 3), and a level
    /// it doesn't know lowered to `high` — `xhigh` came with Opus 4.7, `max` with 4.6, Opus 4.5 has neither.
    static func effort(_ asked: String?, for model: String) -> String? {
        guard let asked, !asked.isEmpty else { return nil }
        let words = model.split(separator: "-")
        let isOpus45 = words.count >= 4 && words[1] == "opus" && words[2] == "4" && words[3] == "5"
        guard thinksAdaptively(model) || isOpus45 else { return nil }
        let isFour = words.count >= 3 && words[2] == "4"
        let minor = words.count > 3 ? Int(words[3]) ?? 0 : 0
        switch asked {
        case "xhigh" where isFour && minor < 7: return "high"
        case "max" where isOpus45: return "high"
        default: return asked
        }
    }

    /// Models that take `thinking: {type: "adaptive"}`: every Claude 5, and Opus and Sonnet from 4.6.
    static func thinksAdaptively(_ model: String) -> Bool {
        let words = model.split(separator: "-")
        // claude-<family>-<major>[-<minor>][-<date>]; the old claude-3-7-sonnet order has no adaptive thinking.
        guard words.count >= 3, words[0] == "claude", ["opus", "sonnet", "haiku", "fable", "mythos"].contains(words[1]),
              let major = Int(words[2]) else { return false }
        let minor = words.count > 3 ? Int(words[3]).flatMap { $0 < 100 ? $0 : nil } ?? 0 : 0
        if major >= 5 { return true }
        return major == 4 && minor >= 6 && ["opus", "sonnet"].contains(words[1])
    }

    static let cacheMark: JSONValue = .object(["type": .string("ephemeral")])

    /// The messages with a cache mark on the last one's last block, where the API takes one — and on the first one's,
    /// the opening question with its briefing: when old tool results are cleared in between, the prefix up to there
    /// is still read back from the cache. With the instructions' mark that makes three of the four the API allows.
    static func cached(_ messages: [JSONValue]) -> [JSONValue] {
        var messages = messages
        var indices = [messages.count - 1]
        if messages.count >= 3 { indices.append(0) }
        for index in indices where messages.indices.contains(index) {
            guard var message = messages[index].objectValue, var content = message["content"]?.arrayValue,
                  var block = content.last?.objectValue,
                  ["text", "tool_result", "tool_use", "image"].contains(block["type"]?.stringValue ?? "") else { continue }
            block["cache_control"] = cacheMark
            content[content.count - 1] = .object(block)
            message["content"] = .array(content)
            messages[index] = .object(message)
        }
        return messages
    }

    /// Claude's messages: tool results go in a user turn, and turns of the same role are joined,
    /// so a tool turn followed by the user's next message becomes one user turn.
    static func messages(_ messages: [ModelMessage]) -> [JSONValue] {
        var result: [(role: String, content: [JSONValue])] = []
        for message in messages {
            let role = message.role == .assistant ? "assistant" : "user"
            let content = message.parts.compactMap(block)
            guard !content.isEmpty else { continue }
            if result.last?.role == role {
                result[result.count - 1].content += content
            } else {
                result.append((role, content))
            }
        }
        return result.map { .object(["role": .string($0.role), "content": .array($0.content)]) }
    }

    static func block(_ part: MessagePart) -> JSONValue? {
        switch part {
        case .text(let text):
            return text.isEmpty ? nil : .object(["type": .string("text"), "text": .string(text)])
        case .toolCall(let call):
            return .object(["type": .string("tool_use"), "id": .string(call.id), "name": .string(call.name), "input": call.arguments])
        case .toolResult(let callID, let result):
            // With pictures, the content is a list: the text, then each picture.
            let content: JSONValue = result.images.isEmpty ? .string(result.content)
                : .array([.object(["type": .string("text"), "text": .string(result.content.isEmpty ? " " : result.content)])] + result.images.compactMap { block(.image($0)) })
            var block: [String: JSONValue] = ["type": .string("tool_result"), "tool_use_id": .string(callID), "content": content]
            if result.isError { block["is_error"] = .bool(true) }
            return .object(block)
        case .opaque(let provider, let block):
            return provider == Self.provider ? block : nil
        case .image(let image):
            return .object(["type": .string("image"), "source": .object([
                "type": .string("base64"), "media_type": .string(image.mediaType), "data": .string(image.data.base64EncodedString()),
            ])])
        }
    }
}

/// Folds the Messages API's stream into `ModelEvent`s: text as it arrives, and at `message_stop` the whole turn.
struct AnthropicStreamDecoder {
    private enum Block {
        case text(String)
        case toolUse(id: String, name: String, json: String)
        /// Thinking, a fallback marker or any other block, rebuilt field by field from its deltas.
        case other([String: JSONValue])
    }

    private var blocks: [Int: Block] = [:]
    /// How much of each tool call's input was last told, so it's told again every couple of kilobytes, not per piece.
    private var told: [Int: Int] = [:]
    private var stopReason: StopReason = .endTurn
    private var usage = TokenUsage(input: 0, output: 0)
    private var hasUsage = false

    mutating func consume(_ event: ServerSentEvent) throws -> [ModelEvent] {
        let json = try JSONValue(json: Data(event.data.utf8))
        switch json["type"]?.stringValue {
        case "content_block_start":
            guard let index = json["index"]?.intValue, let block = json["content_block"]?.objectValue else { return [] }
            switch block["type"]?.stringValue {
            case "text":
                let text = block["text"]?.stringValue ?? ""
                blocks[index] = .text(text)
                return text.isEmpty ? [] : [.text(text)]
            case "tool_use":
                let id = block["id"]?.stringValue ?? "", name = block["name"]?.stringValue ?? ""
                blocks[index] = .toolUse(id: id, name: name, json: "")
                told[index] = 0
                return id.isEmpty ? [] : [.toolCall(id: id, name: name, inputSoFar: 0)]
            default:
                blocks[index] = .other(block)
            }
            return []
        case "content_block_delta":
            guard let index = json["index"]?.intValue, let delta = json["delta"], let block = blocks[index] else { return [] }
            switch (block, delta["type"]?.stringValue) {
            case (.text(let text), "text_delta"):
                let fragment = delta["text"]?.stringValue ?? ""
                blocks[index] = .text(text + fragment)
                return [.text(fragment)]
            case (.toolUse(let id, let name, let partial), "input_json_delta"):
                let json = partial + (delta["partial_json"]?.stringValue ?? "")
                blocks[index] = .toolUse(id: id, name: name, json: json)
                if !id.isEmpty, json.utf8.count - (told[index] ?? 0) >= 2_048 {
                    told[index] = json.utf8.count
                    return [.toolCall(id: id, name: name, inputSoFar: json.utf8.count)]
                }
            case (.other(var fields), "thinking_delta"):
                let fragment = delta["thinking"]?.stringValue ?? ""
                fields["thinking"] = .string((fields["thinking"]?.stringValue ?? "") + fragment)
                blocks[index] = .other(fields)
                return fragment.isEmpty ? [] : [.thinking(fragment)]
            case (.other(var fields), "signature_delta"):
                fields["signature"] = delta["signature"]
                blocks[index] = .other(fields)
            default:
                break
            }
            return []
        case "message_start":
            // Input, counting what the prompt cache read and wrote.
            if let counts = json["message"]?["usage"] {
                usage.input = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .compactMap { counts[$0]?.intValue }.reduce(0, +)
                usage.output = counts["output_tokens"]?.intValue ?? 0
                usage.cached = counts["cache_read_input_tokens"]?.intValue ?? 0
                usage.cacheWrite = counts["cache_creation_input_tokens"]?.intValue ?? 0
                hasUsage = true
            }
            return []
        case "message_delta":
            if let reason = json["delta"]?["stop_reason"]?.stringValue { stopReason = Self.stopReason(reason) }
            if let output = json["usage"]?["output_tokens"]?.intValue {
                usage.output = output
                hasUsage = true
            }
            return []
        case "message_stop":
            return [.finished(ModelTurn(parts: try finalParts(), stopReason: stopReason, usage: hasUsage ? usage : nil))]
        case "error":
            throw ProviderError.api(
                type: json["error"]?["type"]?.stringValue ?? "error",
                message: json["error"]?["message"]?.stringValue ?? event.data
            )
        default:
            // content_block_stop, ping.
            return []
        }
    }

    private func finalParts() throws -> [MessagePart] {
        var parts: [MessagePart] = []
        for index in blocks.keys.sorted() {
            switch blocks[index]! {
            case .text(let text):
                if !text.isEmpty { parts.append(.text(text)) }
            case .toolUse(let id, let name, let json):
                let arguments: JSONValue
                if json.isEmpty {
                    arguments = .object([:])
                } else {
                    do {
                        arguments = try JSONValue(json: Data(json.utf8))
                    } catch {
                        // A call cut off by the output limit is reported as such, as the OpenAI backends do: the
                        // runtime asks again with room instead of running half a call.
                        guard stopReason == .maxTokens else {
                            throw ProviderError.invalidResponse("tool input for \(name) is not JSON")
                        }
                        arguments = .object([:])
                    }
                }
                parts.append(.toolCall(ToolCall(id: id, name: name, arguments: arguments)))
            case .other(let fields):
                // Thinking cut off before its signature came can't be sent back: the API refuses a thinking block
                // without one. It was shown as it came; the turn goes on without it.
                if fields["type"]?.stringValue == "thinking", (fields["signature"]?.stringValue ?? "").isEmpty { continue }
                parts.append(.opaque(provider: AnthropicBackend.provider, block: .object(fields)))
            }
        }
        return Self.droppingDeclinedPartial(parts)
    }

    /// After a classifier declines mid-output and a fallback model continues, the blocks before the last
    /// `fallback` marker other than text belong to the declined attempt and must not be sent back.
    static func droppingDeclinedPartial(_ parts: [MessagePart]) -> [MessagePart] {
        guard let boundary = parts.lastIndex(where: { opaqueType($0) == "fallback" }) else { return parts }
        let kept = parts[..<boundary].filter { if case .text = $0 { true } else { false } }
        return kept + parts[boundary...]
    }

    private static func opaqueType(_ part: MessagePart) -> String? {
        if case .opaque(_, let block) = part { block["type"]?.stringValue } else { nil }
    }

    static func stopReason(_ reason: String) -> StopReason {
        switch reason {
        case "tool_use": .toolUse
        case "max_tokens", "model_context_window_exceeded": .maxTokens
        case "refusal": .refusal
        default: .endTurn
        }
    }
}
