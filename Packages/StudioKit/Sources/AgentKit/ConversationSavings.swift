import Foundation

/// A bridge has no access to the agent's retained transcript. Keep references short-lived
/// and let the agent request the full instructions after a context reset.
public struct SkillDelivery: Sendable {
    private var recent: [String: (turn: Int, text: String)] = [:]
    private var turn = 0

    public init() {}

    public mutating func beginTurn() {
        turn += 1
        recent = recent.filter { turn - $0.value.turn <= 3 }
    }

    public mutating func deliver(_ result: ToolResult, arguments: JSONValue) -> ToolResult {
        guard !result.isError, result.images.isEmpty,
              let name = arguments["name"]?.stringValue?.lowercased(), !name.isEmpty,
              result.content.utf8.count >= 256, result.content.utf8.count <= 65_536 else { return result }
        if arguments["reload"] != .bool(true), let prior = recent[name],
           prior.text.utf8.elementsEqual(result.content.utf8) {
            return ToolResult("Unchanged skill \(name). Follow the instructions already loaded. If unavailable, call use_skill again with reload=true.")
        }
        if recent.count >= 16 { recent.removeAll(keepingCapacity: true) }
        recent[name] = (turn, result.content)
        return result
    }
}

/// Only exact requests for the recorded task history may be answered without a model.
public enum TaskRecap: Sendable {
    case status, summary

    public init?(_ text: String) {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let phrase = words.reversed().drop(while: { ".?!".contains($0) }).reversed()
        switch String(phrase) {
        case "статус задачи", "какой статус задачи", "task status": self = .status
        case "дай суммари что сделали", "дай суммари", "что сделали", "что сделали по задаче",
             "итоги задачи", "task summary", "what did we do": self = .summary
        default: return nil
        }
    }

    /// Show excerpts verbatim. Keep the end of long answers, where checks and open issues often are.
    public static func excerpts(_ answers: [String]) -> String {
        answers.suffix(3).map { answer in
            guard answer.count > 600 else { return answer }
            return String(answer.prefix(360)) + " … " + String(answer.suffix(220))
        }.joined(separator: "\n\n")
    }
}
