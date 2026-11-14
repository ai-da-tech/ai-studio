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

public enum MessagePart: Sendable, Equatable, Codable {
    case text(String)
    case toolCall(ToolCall)
    case toolResult(callID: String, result: ToolResult)
    /// A block only its provider understands, such as a Claude thinking block, kept exactly as it came
    /// so the backend can send it back unchanged. Other backends leave it out.
    case opaque(provider: String, block: JSONValue)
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

    public init(model: String, system: String, messages: [ModelMessage], tools: [ToolSpec], maxTokens: Int) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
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
public struct ModelTurn: Sendable, Equatable {
    public let parts: [MessagePart]
    public let stopReason: StopReason

    public init(parts: [MessagePart], stopReason: StopReason) {
        self.parts = parts
        self.stopReason = stopReason
    }

    public var toolCalls: [ToolCall] {
        parts.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
    }
}

public enum ModelEvent: Sendable, Equatable {
    /// Answer text as it streams, for display. The turn's parts are what goes into the conversation.
    case text(String)
    /// The last event of a turn.
    case finished(ModelTurn)
}

/// One way of reaching a model: the Claude API, an OpenAI-compatible server, a subscription, a model on this Mac.
public protocol ModelBackend: Sendable {
    /// Streams one model turn: text as it arrives, then the whole turn.
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error>
}
