import Foundation

/// Keeps a conversation within the context the user chose for its model: the oldest turns go first, whole —
/// a cut falls only before one of the user's messages, so a tool call never loses its result.
public enum ContextBudget {
    /// A rough count that errs high: a token for every three bytes of UTF-8, which Cyrillic and code reach
    /// sooner than English does.
    static func tokens(_ text: String) -> Int { text.utf8.count / 3 + 1 }

    static func tokens(_ message: ModelMessage) -> Int {
        message.parts.reduce(4) { sum, part in
            switch part {
            case .text(let text): sum + tokens(text)
            case .toolCall(let call): sum + tokens(call.name) + call.arguments.json().count / 3
            case .toolResult(_, let result): sum + tokens(result.content)
            case .opaque(_, let block): sum + block.json().count / 3
            }
        }
    }

    /// What of `messages` goes to the model when it may see `limit` tokens with `system` and `tools`
    /// alongside. Without a limit, or when all fits, everything. Otherwise the conversation from the earliest of
    /// the user's messages that leaves it within the limit — the last one at least — and, as earlier turns were
    /// left out, without the providers' own blocks (Claude's thinking) before that last message: they are valid
    /// only after the history they were written on.
    public static func fit(_ messages: [ModelMessage], system: String, tools: [ToolSpec], limit: Int?) -> [ModelMessage] {
        guard let limit, limit > 0 else { return messages }
        let fixed = tokens(system) + tools.reduce(0) { $0 + tokens($1.name) + tokens($1.description) + $1.inputSchema.json().count / 3 }
        let sizes = messages.map(tokens)
        guard fixed + sizes.reduce(0, +) > limit else { return messages }
        let starts = messages.indices.filter { messages[$0].role == .user }
        guard let last = starts.last else { return messages }
        let cut = starts.first { start in fixed + sizes[start...].reduce(0, +) <= limit } ?? last
        guard cut > 0 else { return messages }
        return messages[cut...].enumerated().map { offset, message in
            guard cut + offset < last else { return message }
            let parts = message.parts.filter { if case .opaque = $0 { false } else { true } }
            return ModelMessage(role: message.role, parts: parts)
        }
    }
}
