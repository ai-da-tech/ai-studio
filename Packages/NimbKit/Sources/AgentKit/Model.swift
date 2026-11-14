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
    case maxTokens
}

public enum ModelEvent: Sendable, Equatable {
    case text(String)
    case toolCall(ToolCall)
    case finished(StopReason)
}

/// One way of reaching a model: the Claude API, an OpenAI-compatible server, a subscription, a model on this Mac.
public protocol ModelBackend: Sendable {
    /// Streams one model turn: text fragments and complete tool calls.
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error>
}
