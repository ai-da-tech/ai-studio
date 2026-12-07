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
            // Claude counts about width × height / 750 for a picture, at most some 1,600 tokens once scaled.
            case .image: sum + 1_600
            }
        }
    }

    /// The whole request's size in tokens, roughly.
    public static func size(_ messages: [ModelMessage], system: String, tools: [ToolSpec]) -> Int {
        tokens(system) + tools.reduce(0) { $0 + tokens($1.name) + tokens($1.description) + $1.inputSchema.json().count / 3 }
            + messages.reduce(0) { $0 + tokens($1) }
    }

    /// Where to cut so that the turns kept come to `keep` tokens at most: one of the user's messages, after the
    /// first; nil when there is nothing before the last question to fold.
    static func compactionCut(_ messages: [ModelMessage], keep: Int) -> Int? {
        let starts = messages.indices.filter { messages[$0].role == .user }
        guard let last = starts.last, last > 0 else { return nil }
        let sizes = messages.map(tokens)
        return starts.first { $0 > 0 && sizes[$0...].reduce(0, +) <= keep } ?? last
    }

    /// How the earlier conversation's summary opens the one kept.
    public static let summaryHeading = "[Summary of the earlier conversation, written when it grew too long]"

    /// The turns to fold as plain text for the model that sums them up: tool calls and their results shortened,
    /// at most `limit` bytes, the latest kept when there is more.
    static func plainText(_ messages: some Collection<ModelMessage>, limit: Int) -> String {
        var lines: [String] = []
        for message in messages {
            for part in message.parts {
                switch part {
                case .text(let text) where !text.isEmpty:
                    lines.append((message.role == .user ? "User: " : "Assistant: ") + text)
                case .toolCall(let call):
                    lines.append("Assistant called \(call.name): " + String(decoding: call.arguments.json(), as: UTF8.self).prefix(600))
                case .toolResult(_, let result):
                    lines.append((result.isError ? "Tool failed: " : "Tool result: ") + result.content.prefix(1_500)
                                 + (result.content.count > 1_500 ? " …" : ""))
                case .image:
                    lines.append("User: [a picture]")
                default:
                    break
                }
            }
        }
        var text = lines.joined(separator: "\n\n")
        if text.utf8.count > limit { text = "…" + String(decoding: text.utf8.suffix(limit), as: UTF8.self) }
        return text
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
        return withoutOwnBlocks(Array(messages[cut...]))
    }

    /// The providers' own blocks (Claude's thinking) left out before the last of the user's messages: written on
    /// a history that is no longer there, they would no longer be valid.
    static func withoutOwnBlocks(_ messages: [ModelMessage]) -> [ModelMessage] {
        let last = messages.lastIndex { $0.role == .user } ?? 0
        return messages.enumerated().map { index, message in
            guard index < last else { return message }
            return ModelMessage(role: message.role, parts: message.parts.filter { if case .opaque = $0 { false } else { true } })
        }
    }
}
