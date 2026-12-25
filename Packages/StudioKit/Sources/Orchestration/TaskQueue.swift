import Foundation
import Store

public struct TaskQueue: Codable, Equatable, Sendable {
    public struct Message: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public var text: String
        public let files: [URL]
        public let automation: Bool
        // Older saved queues omit this field.
        fileprivate var priority: Bool?
        public var isPriority: Bool { priority == true }

        public init(text: String, files: [URL], automation: Bool = false) {
            self.id = UUID()
            self.text = text
            self.files = files
            self.automation = automation
        }
    }

    public static func setPriority(_ high: Bool, for id: UUID, in messages: inout [Message]) {
        guard let index = messages.firstIndex(where: { $0.id == id }), messages[index].isPriority != high else { return }
        var message = messages.remove(at: index)
        message.priority = high ? true : nil
        let boundary = messages.firstIndex { !$0.isPriority } ?? messages.endIndex
        messages.insert(message, at: boundary)
    }

    public enum Move: Sendable { case first, up, down, last }
    public static func move(_ id: UUID, to position: Move, in messages: inout [Message]) {
        guard let from = messages.firstIndex(where: { $0.id == id }) else { return }
        let boundary = messages.firstIndex { !$0.isPriority } ?? messages.endIndex
        let range = messages[from].isPriority ? 0..<boundary : boundary..<messages.endIndex
        let to = switch position {
        case .first: range.lowerBound
        case .up: max(range.lowerBound, from - 1)
        case .down: min(range.upperBound - 1, from + 1)
        case .last: range.upperBound - 1
        }
        guard to != from else { return }
        let item = messages.remove(at: from)
        messages.insert(item, at: to)
    }

    public var messages: [Message]
    public var reports: [TaskReport]
    public var paused: Bool

    public init(messages: [Message] = [], reports: [TaskReport] = [], paused: Bool = false) {
        self.messages = messages
        self.reports = reports
        self.paused = paused
    }

    public func save(for id: UUID, in store: TaskStore) throws {
        let empty = messages.isEmpty && reports.isEmpty && !paused
        try store.saveQueuedWork(empty ? nil : JSONEncoder().encode(self), for: id)
    }

    public static func restore(for id: UUID, in store: TaskStore) throws -> Self {
        guard let data = try store.queuedWork(for: id) else { return Self() }
        var state = try JSONDecoder().decode(Self.self, from: data)
        // Restoring a window must never execute commands without user action.
        state.paused = true
        return state
    }
}

/// Signal prolonged inspection without preventing read-only investigations from finishing.
public struct TaskInspection: Sendable {
    private var started: Date?
    private var reads = 0
    private var recent: [String] = []
    public init() {}

    public mutating func record(tool: String, observation: String = "", at now: Date) -> Bool {
        guard ["read_file", "list_files", "find_symbol", "find_references", "code_outline", "search_task_history",
               "search_files", "read", "search", "list"].contains(tool.lowercased()) else {
            self = Self()
            return false
        }
        let first = started ?? now
        started = first
        reads += 1
        // Interleaved repeated reads can evade ordered cycle matching. Only compare unchanged results.
        if !observation.isEmpty {
            recent.append(observation)
            if recent.count > 16 { recent.removeFirst() }
        }
        let elapsed = now.timeIntervalSince(first)
        let revisiting = recent.count >= 8 && Set(recent).count <= recent.count / 2
        return (reads >= 12 && elapsed >= 180) || (revisiting && elapsed >= 60)
    }
}

/// Match three consecutive copies of the same sequence, including alternating assignments.
public struct TaskRepetition: Sendable {
    private var recent: [String] = []
    public init() {}

    public func repeats(_ key: String) -> Bool {
        let items = recent + [key]
        return (1...8).contains { width in
            guard items.count >= width * 3 else { return false }
            let tail = items.suffix(width)
            return tail.elementsEqual(items.dropLast(width).suffix(width))
                && tail.elementsEqual(items.dropLast(2 * width).suffix(width))
        }
    }

    public mutating func record(_ key: String) {
        recent.append(key)
        if recent.count > 23 { recent.removeFirst() }
    }

    public static func transfer(to agent: String, note: String) -> String {
        agent + "\n" + note.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

public enum TurnRecovery {
    public static func retryStartup(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
    }

    public static func interrupted(_ reason: String?) -> Bool {
        switch reason {
        case nil, "error", "ended", "cancelled", "max_tokens", "max_turn_requests": true
        default: false
        }
    }
}
