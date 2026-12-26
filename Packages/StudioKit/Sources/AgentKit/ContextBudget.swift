import Foundation

/// Keeps a conversation within the context the user chose for its model: the oldest turns go first, whole —
/// a cut falls only before one of the user's messages, so a tool call never loses its result.
public enum ContextBudget {
    /// Only refer to a complete result still present in the request, after executing
    /// the new call normally. The transcript UI receives the original tool events.
    static func referencingReads(_ calls: [ToolCall], results: [MessagePart], in messages: [ModelMessage]) -> [MessagePart] {
        let minimumBytes = 512
        func reusable(_ call: ToolCall) -> Bool {
            switch call.name {
            case "read_file", "list_files", "find_symbol", "find_references", "code_outline": true
            case "use_skill": call.arguments["reload"] != .bool(true)
            default: false
            }
        }
        guard calls.contains(where: reusable) else { return results }
        var originals: [(ToolCall, String)] = []
        var pending: [String: ToolCall] = [:]
        for message in messages.reversed().prefix(24).reversed() {
            for part in message.parts {
                switch part {
                case .toolCall(let call) where reusable(call):
                    pending[call.id] = call
                case .toolResult(let id, let result):
                    if let call = pending.removeValue(forKey: id), !result.isError, result.images.isEmpty,
                       !result.content.hasPrefix(clearedMark), result.content.utf8.count >= minimumBytes {
                        originals.append((call, result.content))
                    }
                default: break
                }
            }
        }
        var compact = results
        for (index, call) in calls.enumerated() where reusable(call) {
            guard case .toolResult(_, let result) = results[index], !result.isError, result.images.isEmpty,
                  result.content.utf8.count >= minimumBytes else { continue }
            if let match = originals.last(where: { $0.0.name == call.name && $0.0.arguments == call.arguments }),
               match.1.utf8.elementsEqual(result.content.utf8) {
                let reference = "[Read again, unchanged. See \(call.name) result \(match.0.id) above. If cleared, request a narrower range or reload the skill.]"
                if reference.utf8.count < result.content.utf8.count {
                    compact[index] = .toolResult(callID: call.id, result: ToolResult(reference))
                }
            } else {
                originals.append((call, result.content))
            }
        }
        return compact
    }

    // A large model window is headroom for a single job. Fold older turns in batches.
    static func historyWindow(_ budget: Int) -> Int { min(budget, 64_000) }

    public static func takeReports(from queue: inout [String]) -> String? {
        guard let first = queue.first else { return nil }
        var batch = first
        var count = 1
        while count < queue.count, batch.utf8.count + 2 + queue[count].utf8.count <= 12_000 {
            batch += "\n\n" + queue[count]
            count += 1
        }
        queue.removeFirst(count)
        return batch
    }

    /// A rough count that errs high: a token for every three bytes of UTF-8, which Cyrillic and code reach
    /// sooner than English does.
    static func tokens(_ text: String) -> Int { text.utf8.count / 3 + 1 }

    static func tokens(_ message: ModelMessage) -> Int {
        message.parts.reduce(4) { sum, part in
            switch part {
            case .text(let text): sum + tokens(text)
            case .toolCall(let call): sum + tokens(call.name) + call.arguments.json().count / 3
            case .toolResult(_, let result): sum + tokens(result.content) + result.images.count * 1_600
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
        return suffixStart(messages, budget: keep, fallback: last, minimum: 1)
    }

    // Walk the tail once. Re-summing every candidate suffix was quadratic on long chats.
    private static func suffixStart(_ messages: [ModelMessage], budget: Int, fallback: Int, minimum: Int) -> Int {
        var left = budget
        var start = fallback
        for i in messages.indices.reversed() {
            if i < minimum { break }
            left -= tokens(messages[i])
            if left < 0 { break }
            if messages[i].role == .user { start = i }
            if i == 0 { return 0 }
        }
        return start
    }

    /// How the earlier conversation's summary opens the one kept.
    public static let summaryHeading = "[Summary of the earlier conversation, written when it grew too long]"

    /// The turns to fold as plain text for the model that sums them up: tool calls and their results shortened,
    /// Keep the original brief (or previous summary) as well as recent work.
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
        let text = lines.joined(separator: "\n\n")
        guard text.utf8.count > limit else { return text }
        let marker = "\n…\n"
        guard limit >= marker.utf8.count else { return "" }
        let available = limit - marker.utf8.count
        let head = min(8_192, (available + 3) / 4)
        var prefix = text.utf8.prefix(head)
        var suffix = text.utf8.suffix(available - head)
        while prefix.endIndex.samePosition(in: text.unicodeScalars) == nil { prefix = prefix.dropLast() }
        while suffix.startIndex.samePosition(in: text.unicodeScalars) == nil { suffix = suffix.dropFirst() }
        return String(decoding: prefix, as: UTF8.self) + marker + String(decoding: suffix, as: UTF8.self)
    }

    /// What of `messages` goes to the model when it may see `limit` tokens with `system` and `tools`
    /// alongside. Without a limit, or when all fits, everything. Otherwise the conversation from the earliest of
    /// the user's messages that leaves it within the limit — the last one at least — and, as earlier turns were
    /// left out, without the providers' own blocks (Claude's thinking) before that last message: they are valid
    /// only after the history they were written on.
    public static func fit(_ messages: [ModelMessage], system: String, tools: [ToolSpec], limit: Int?) -> [ModelMessage] {
        guard let limit, limit > 0 else { return messages }
        let fixed = tokens(system) + tools.reduce(0) { $0 + tokens($1.name) + tokens($1.description) + $1.inputSchema.json().count / 3 }
        guard let last = messages.lastIndex(where: { $0.role == .user }) else { return messages }
        let cut = suffixStart(messages, budget: limit - fixed, fallback: last, minimum: 0)
        guard cut > 0 else { return messages }
        return withoutOwnBlocks(Array(messages[cut...]))
    }

    /// The providers' own blocks (Claude's thinking) left out before the last of the user's messages: written on
    /// a history that is no longer there, they would no longer be valid.
    static func withoutOwnBlocks(_ messages: [ModelMessage]) -> [ModelMessage] {
        let last = messages.lastIndex { $0.role == .user } ?? 0
        return messages.enumerated().map { index, message in
            guard index < last else { return message }
            return ModelMessage(role: message.role, parts: message.parts.filter { !$0.isOwnBlock })
        }
    }

    /// Whether a provider refused the request for being longer than the model's context, as each says it.
    public static func isOverflow(_ error: any Error) -> Bool {
        let said = "\(error) \(error.localizedDescription)".lowercased()
        return ["prompt is too long", "context_length_exceeded", "maximum context length", "context window", "too many tokens",
                "model_context_window_exceeded"].contains { said.contains($0) }
    }

    /// Another agent's report as the asking agent reads it: whole up to `limit` characters, else its beginning and
    /// its end — where the findings and the conclusion are — with how much was left out between them. A subagent or
    /// colleague that pastes whole files would otherwise fill the asker's context on every step after.
    public static func report(_ text: String, limit: Int = 3_000) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit * 2 / 3), tail = text.suffix(limit / 3)
        return head + "\n\n[… \(text.count - head.count - tail.count) characters of the report left out by AI Studio …]\n\n" + tail
    }

    /// Old results are left alone until they come to this many tokens, and to half of the conversation.
    static let clearedAbove = 40_000

    /// How a cleared tool result begins.
    static let clearedMark = "[Cleared by AI Studio to keep the conversation small"

    /// The conversation with old tool results cleared — each step sends the whole conversation again, and a file
    /// read early on is paid for on every step after. The latest `keep` results stay whole; the older ones are
    /// cleared together once they come to `above` tokens, so the prompt cache misses once, not on every step.
    /// A result is cleared before the user's last message (the providers' own blocks before it go too, as when the
    /// conversation is cut), or later where no provider's block (Claude's thinking) follows it: those are valid
    /// only after the history they were written on.
    /// The pictures of tool results kept: the latest `keep`, the older ones named in their text — a run that looks at
    /// screen after screen doesn't send every one again with every step.
    public static func keepingLatestImages(_ messages: [ModelMessage], keep: Int = 3) -> [ModelMessage] {
        var left = keep
        var kept = messages
        for m in kept.indices.reversed() {
            var parts = kept[m].parts
            var changed = false
            for p in parts.indices.reversed() {
                guard case .toolResult(let id, let result) = parts[p], !result.images.isEmpty else { continue }
                if left >= result.images.count {
                    left -= result.images.count
                } else {
                    parts[p] = .toolResult(callID: id, result: result.withoutImages)
                    changed = true
                }
            }
            if changed { kept[m] = ModelMessage(role: kept[m].role, parts: parts) }
        }
        return kept
    }

    /// The conversation as it is kept: tool results' pictures named, not kept.
    public static func withoutImages(_ messages: [ModelMessage]) -> [ModelMessage] {
        keepingLatestImages(messages, keep: 0)
    }

    public static func clearingOldResults(_ messages: [ModelMessage], keep: Int = 4, above: Int = 20_000) -> [ModelMessage] {
        let lastUser = messages.lastIndex { $0.role == .user } ?? 0
        let lastOwnBlock = messages.lastIndex { $0.parts.contains(where: \.isOwnBlock) } ?? -1
        var places: [(message: Int, part: Int, tokens: Int)] = []
        for (m, message) in messages.enumerated() {
            for (p, part) in message.parts.enumerated() {
                if case .toolResult(_, let result) = part { places.append((m, p, tokens(result.content))) }
            }
        }
        let clearable = places.dropLast(keep).filter { place in
            guard place.tokens > 200, case .toolResult(_, let result) = messages[place.message].parts[place.part],
                  !result.content.hasPrefix(clearedMark) else { return false }
            return place.message < lastUser || place.message > lastOwnBlock
        }
        guard clearable.reduce(0, { $0 + $1.tokens }) > above else { return messages }
        var cleared = messages
        for place in clearable {
            guard case .toolResult(let id, let result) = cleared[place.message].parts[place.part] else { continue }
            let lines = result.content.split(separator: "\n", omittingEmptySubsequences: false).count
            let start = String(result.content.prefix(300)).replacingOccurrences(of: "\n", with: " ")
            var parts = cleared[place.message].parts
            parts[place.part] = .toolResult(callID: id, result: ToolResult(
                "\(clearedMark): \(lines) lines, which began: \(start) … Call the tool again if you need it.]", isError: result.isError))
            cleared[place.message] = ModelMessage(role: cleared[place.message].role, parts: parts)
        }
        return clearable.contains { $0.message < lastUser } ? withoutOwnBlocks(cleared) : cleared
    }
}
