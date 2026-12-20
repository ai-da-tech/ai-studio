import Foundation

/// A local training example contains only the explicit prompt and the approved reply.
public enum AnswerDataset {
    private struct Message: Codable {
        let role: String
        let content: String
    }

    private struct Row: Codable {
        let messages: [Message]
    }

    public static func export(_ entries: [TaskEntry], ratings: [UUID: AnswerFeedback]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var seen = Set<String>()
        return try entries.compactMap { entry -> String? in
            guard ratings[entry.id] == .accepted, let answer = entry.reviewableAnswer,
                  case .turn(_, let prompt, _, _, _, _) = entry.kind,
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let row = Row(messages: [Message(role: "user", content: prompt), Message(role: "assistant", content: answer.text)])
            let encoded = String(decoding: try encoder.encode(row), as: UTF8.self)
            return seen.insert(encoded).inserted ? encoded : nil
        }.joined(separator: "\n")
    }

    public enum Problem: LocalizedError {
        case secret(Int), duplicate(Int), conflict(Int), invalid(Int)

        public var errorDescription: String? {
            switch self {
            case .secret(let line): String(localized: "Possible secret in example \(line). Remove it before saving.")
            case .duplicate(let line): String(localized: "Duplicate example at line \(line).")
            case .conflict(let line): String(localized: "Different replies to the same prompt at line \(line).")
            case .invalid(let line): String(localized: "Invalid training example at line \(line).")
            }
        }
    }

    private static func sensitive(_ value: String) -> Bool {
        let pattern = #"(?i)-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----|\bBearer\s+[a-z0-9._~+/-]{12,}|\b(?:api[_-]?key|password|access[_-]?token|client[_-]?secret)["']?\s*[:=]\s*["']?[^\s"']{6,}|\b(?:gh[pousr]_|github_pat_|sk-)[a-z0-9_-]{16,}|://[^/\s:@]+:[^/\s@]+@"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    public static func validate(_ preview: String) throws {
        let lines = preview.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        var prompts = [String: String]()
        for (index, line) in lines.enumerated() {
            let number = index + 1
            let data = Data(line.utf8)
            guard let row = try? JSONDecoder().decode(Row.self, from: data),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object.count == 1, let messages = object["messages"] as? [[String: String]],
                  messages.allSatisfy({ $0.count == 2 }) else { throw Problem.invalid(number) }
            guard row.messages.map(\.role) == ["user", "assistant"],
                  row.messages.allSatisfy({ !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw Problem.invalid(number)
            }
            if row.messages.contains(where: { sensitive($0.content) }) { throw Problem.secret(number) }
            let prompt = row.messages[0].content.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = row.messages[1].content
            if let previous = prompts[prompt] {
                throw previous == answer ? Problem.duplicate(number) : Problem.conflict(number)
            }
            prompts[prompt] = answer
        }
    }
}
