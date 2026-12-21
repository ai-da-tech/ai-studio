import Foundation

/// What the user wrote while an agent worked, given to the turn at work rather than waiting for its end. It is in the
/// conversation the moment it is sent — pending until the agent takes it (AI Studio's own agent between its steps, an
/// agent's program when it accepts the message), then taken. One that can't be given to the turn is not one of these:
/// it waits, queued, for the turn's end.
public struct AddedMessage: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// Sent, not yet read by the agent.
        case pending
        /// The agent has it.
        case taken
    }

    public let id: UUID
    public let text: String
    /// The names of the files that went with it, shown when there is no text.
    public let fileNames: [String]
    public var state: State
    /// Position when sent, independent of when the program acknowledges delivery.
    public var afterSteps = 0
    public var afterThoughts = 0

    public init(id: UUID = UUID(), text: String, fileNames: [String] = [], state: State = .pending) {
        self.id = id
        self.text = text
        self.fileNames = fileNames
        self.state = state
    }

    /// What the conversation shows of it: the text, or the files' names for a message that is only files.
    public var shown: String { text.isEmpty ? fileNames.joined(separator: ", ") : text }
}

extension Array where Element == AddedMessage {
    /// The messages with these ids, taken by the agent. Ids not here (the message was withdrawn) are ignored.
    public mutating func markTaken(_ ids: some Sequence<UUID>) {
        let taken = Set(ids)
        for index in indices where taken.contains(self[index].id) { self[index].state = .taken }
    }

    /// Takes the message out — it goes to the queue instead, or was given back. False if it wasn't here.
    @discardableResult
    public mutating func discard(_ id: UUID) -> Bool {
        guard let at = firstIndex(where: { $0.id == id }) else { return false }
        remove(at: at)
        return true
    }

    /// Whether any is still waiting for the agent to read it.
    public var hasPending: Bool { contains { $0.state == .pending } }

    /// The question as it is kept, with what the agent took of these while it worked: kept with the turn, they are in
    /// the conversation rebuilt from the task's history too (a review, 2026-12-17: they were lost with the app).
    public func kept(with question: String) -> String {
        let taken = filter { $0.state == .taken }.map(\.shown).filter { !$0.isEmpty }
        guard !taken.isEmpty else { return question }
        return ([question] + taken.map { "+ " + $0 }).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
