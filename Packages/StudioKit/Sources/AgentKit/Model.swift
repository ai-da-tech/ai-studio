import Foundation

/// The model asking to run a tool.
public struct ToolCall: Sendable, Equatable, Codable {
    /// The provider's id, echoed back with the result.
    public let id: String
    public let name: String
    public let arguments: JSONValue

    public init(id: String, name: String, arguments: JSONValue = .object([:])) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// A picture the user gave with a message, for models that see.
public struct ImagePart: Sendable, Equatable, Codable {
    /// `image/png`, `image/jpeg`, `image/gif`, `image/webp`.
    public let mediaType: String
    public let data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }

    /// `data:image/png;base64,…`, as OpenAI-style APIs take it.
    public var dataURL: String { "data:\(mediaType);base64,\(data.base64EncodedString())" }
}

public enum MessagePart: Sendable, Equatable, Codable {
    case text(String)
    /// A picture in a user's message; backends of models that don't see leave it out.
    case image(ImagePart)
    case toolCall(ToolCall)
    case toolResult(callID: String, result: ToolResult)
    /// A block only its provider understands, such as a Claude thinking block, kept exactly as it came
    /// so the backend can send it back unchanged. Other backends leave it out.
    case opaque(provider: String, block: JSONValue)

    /// The `provider` of a reasoning model's reasoning kept as plain text (DeepSeek, OpenRouter, llama.cpp): its
    /// `field`, `text` and the `server` it came from, sent back to that server only. Unlike Claude's thinking it stays
    /// valid however the history around it changes, so cutting the conversation keeps it.
    public static let reasoningProvider = "reasoning"

    /// A provider's block that is valid only after the very history it was written on, as Claude's thinking is.
    public var isOwnBlock: Bool {
        if case .opaque(let provider, _) = self { provider != Self.reasoningProvider } else { false }
    }
}

extension ModelMessage {
    /// The turn with its tool calls and results told as text, and the providers' own blocks left out: for a request
    /// that offers no tools, which Claude refuses to see calls in (an agent without tools asked in a conversation
    /// another one worked in).
    public var withToolsAsText: ModelMessage {
        let parts = parts.flatMap { part -> [MessagePart] in
            switch part {
            case .toolCall(let call):
                let input = String(decoding: call.arguments.json(), as: UTF8.self)
                return [.text("[Called \(call.name): \(input.count > 2_000 ? input.prefix(2_000) + "…" : input)]")]
            case .toolResult(_, let result):
                return [.text("[\(result.isError ? "Failed" : "Result"): \(result.content)]")] + result.images.map { .image($0) }
            default:
                return part.isOwnBlock ? [] : [part]
            }
        }
        return ModelMessage(role: role == .tool ? .user : role, parts: parts)
    }
}

/// One turn of a conversation in a provider-neutral form; each backend turns it into its own wire format.
public struct ModelMessage: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable {
        case user
        case assistant
        /// Results of the tools the assistant called in the previous turn.
        case tool
    }

    public let role: Role
    public let parts: [MessagePart]

    public init(role: Role, parts: [MessagePart]) {
        self.role = role
        self.parts = parts
    }

    public static func user(_ text: String) -> ModelMessage {
        ModelMessage(role: .user, parts: [.text(text)])
    }

    public var text: String {
        parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
    }
}

public struct ModelRequest: Sendable {
    public let model: String
    public let system: String
    public let messages: [ModelMessage]
    public let tools: [ToolSpec]
    public let maxTokens: Int
    /// How hard the model thinks, in the provider's own words ("low", "high", "max"); nil leaves the model's default.
    public let effort: String?
    /// The context window asked for, in tokens, where the provider lets one choose it (Claude's 1M, Codex);
    /// nil leaves the model's own.
    public let context: Int?

    public init(model: String, system: String, messages: [ModelMessage], tools: [ToolSpec], maxTokens: Int,
                effort: String? = nil, context: Int? = nil) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
        self.effort = effort
        self.context = context
    }

    /// The same request with another output limit.
    public func with(maxTokens: Int) -> ModelRequest {
        ModelRequest(model: model, system: system, messages: messages, tools: tools, maxTokens: maxTokens, effort: effort, context: context)
    }
}

public enum StopReason: Sendable, Equatable {
    case endTurn
    case toolUse
    /// The output limit cut the turn off; a tool call in it may be incomplete.
    case maxTokens
    /// The model declined to continue; the turn's tool calls must not run.
    case refusal
}

/// A finished model turn: everything it produced, in the order the provider needs it back.
/// Tokens a model turn took: what was read and what was written.
public struct TokenUsage: Sendable, Equatable, Codable {
    /// Every token read, the prompt cache's included.
    public var input: Int
    public var output: Int
    /// The part of `input` read back from the prompt cache: an agent reads its whole conversation again at each step,
    /// mostly from there, at about a tenth of the price — so a long run's `input` looks far bigger than it costs.
    public var cached: Int
    /// The part of `input` written to the prompt cache: billed above the full price, once per new prefix. A run
    /// that keeps its prompt stable writes it once and reads it back after; writes on every step mean something
    /// changes the start of the conversation.
    public var cacheWrite: Int

    public init(input: Int, output: Int, cached: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cached = cached
        self.cacheWrite = cacheWrite
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        input = try container.decode(Int.self, forKey: .input)
        output = try container.decode(Int.self, forKey: .output)
        cached = try container.decodeIfPresent(Int.self, forKey: .cached) ?? 0
        cacheWrite = try container.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
    }

    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: a.input + b.input, output: a.output + b.output, cached: a.cached + b.cached, cacheWrite: a.cacheWrite + b.cacheWrite)
    }
}

public struct ModelTurn: Sendable, Equatable {
    public let parts: [MessagePart]
    public let stopReason: StopReason
    /// What it cost, when the provider says.
    public let usage: TokenUsage?

    public init(parts: [MessagePart], stopReason: StopReason, usage: TokenUsage? = nil) {
        self.parts = parts
        self.stopReason = stopReason
        self.usage = usage
    }

    public var toolCalls: [ToolCall] {
        parts.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
    }
}

public enum ModelEvent: Sendable, Equatable {
    /// Answer text as it streams, for display. The turn's parts are what goes into the conversation.
    case text(String)
    /// The model's thinking as it streams, for display only: what goes back to the provider is in the turn's parts.
    case thinking(String)
    /// A tool call the model has begun writing, and how many characters of its input have come: shown as it comes,
    /// so a whole file being written doesn't look like a hang. The call itself is in the finished turn.
    case toolCall(id: String, name: String, inputSoFar: Int)
    /// The last event of a turn.
    case finished(ModelTurn)
}

/// One way of reaching a model: the Claude API, an OpenAI-compatible server, a subscription, a model on this Mac.
public protocol ModelBackend: Sendable {
    /// Streams one model turn: text as it arrives, then the whole turn.
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error>
    /// Whether its model takes pictures in tool results, such as a screenshot; the others get the text only.
    var seesImages: Bool { get }
}

extension ModelBackend {
    public var seesImages: Bool { false }
}
