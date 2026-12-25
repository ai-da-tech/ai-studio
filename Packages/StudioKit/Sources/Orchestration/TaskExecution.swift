import Foundation
import Store

/// Shared by the root task and its children. Missing preferences preserve existing workflows.
public enum TaskExecution {
    public static let soloNote = "Single executor. Do this task yourself. No delegation, subagents, tracking subtasks, handoffs or report polling. Keep permissions and deployment restrictions."
    public static let scopeNote = """
    Keep the approved scope and existing API behaviour. Fix the smallest cause. Do not silently expand a single update into a transaction, new dependencies or unrelated refactoring. Ask before changing semantics. Check the original failure. Before finishing code changes, review the diff against the request, run relevant builds and tests within your permissions, and state what remains unverified. If repeated attempts produce no new evidence, change approach or report the blocker. Distinguish passed, skipped and unverified checks. Never claim an untested scenario passed.
    """

    public static func soloKey(_ id: UUID) -> String { "task.solo." + id.uuidString }

    public static func initialize(_ id: UUID, defaults: UserDefaults = .standard) {
        if defaults.object(forKey: soloKey(id)) == nil { defaults.set(true, forKey: soloKey(id)) }
    }

    /// Only direct instructions at the start of a user message. Never inspect tool output or reports.
    public static func requestsStopAll(_ message: String) -> Bool {
        let text = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
        return ["останови всех", "останови всех агентов", "стоп всем", "stop all agents"].contains(text)
    }

    public static func requestsSolo(_ message: String) -> Bool {
        guard message.first?.isLetter == true else { return false }
        let words = message.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(10)
        let text = words.joined(separator: " ") + " "
        return ["делай сам", "делай все сам", "работай сам", "без агентов", "без субагентов",
                "останови всех агентов", "останови всех и делай", "останови все и делай",
                "work alone", "no subagents", "do it yourself"].contains { text.hasPrefix($0 + " ") }
    }

    public static func duplicate(_ title: String, among tasks: [ProjectTask]) -> Bool {
        func key(_ text: String) -> String {
            text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let candidate = key(title)
        return tasks.contains { $0.status != .done && key($0.title) == candidate }
    }
}

/// A pending report belongs to one child and one assignment. Keep the latest version only.
public struct TaskReport: Codable, Equatable, Sendable {
    public let child: UUID
    public let agent: String
    public let text: String
    // Older queues contain only reports for waiting tasks. Manual review still pauses work.
    private let submittedForReview: Bool?
    public init(child: UUID, agent: String, text: String, submittedForReview: Bool = false) {
        self.child = child
        self.agent = agent
        self.text = text
        self.submittedForReview = submittedForReview ? true : nil
    }

    public func isCurrent(_ task: ProjectTask) -> Bool {
        child == task.id && task.assignee == agent
            && task.status == (submittedForReview == true ? .review : .waiting)
    }

    public func enqueue(in queue: inout [Self]) -> Bool {
        if let index = queue.firstIndex(where: { $0.child == child }) {
            queue[index] = self
            return false
        }
        queue.append(self)
        return true
    }
}
