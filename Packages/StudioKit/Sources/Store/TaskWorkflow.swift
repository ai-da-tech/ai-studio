import Foundation

/// A task's ordered handovers. Completion is reviewed by the user before the next stage.
public struct TaskWorkflow: Codable, Equatable, Sendable {
    public struct Stage: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public var agent: String
        public var instructions: String
        public var started: Date?
        public var accepted: Bool

        public init(agent: String, instructions: String) {
            id = UUID()
            self.agent = agent
            self.instructions = instructions
            accepted = false
        }

        public func answer(in entries: [TaskEntry]) -> String? {
            guard let started else { return nil }
            let note = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            for entry in entries.reversed() where entry.at >= started {
                if case .turn(let worker, let prompt, let answer, _, let error, _) = entry.kind, worker == agent,
                   prompt == note || prompt.hasSuffix("\n\n" + note) {
                    return error == nil && !answer.isEmpty ? answer : nil
                }
            }
            return nil
        }
    }

    public var stages: [Stage]
    public init(stages: [Stage] = []) { self.stages = stages }

    public var current: Stage? { stages.first { !$0.accepted } }

    public var template: TaskWorkflow {
        TaskWorkflow(stages: stages.map { Stage(agent: $0.agent, instructions: $0.instructions) })
    }

    public mutating func start(_ id: UUID, available: Set<String>, now: Date = .now) -> Bool {
        guard let stage = current, stage.id == id, available.contains(stage.agent),
              !stage.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let index = stages.firstIndex(where: { $0.id == id }) else { return false }
        stages[index].started = now
        return true
    }

    public mutating func accept(_ id: UUID, entries: [TaskEntry]) {
        guard let stage = current, stage.id == id, stage.answer(in: entries) != nil,
              let index = stages.firstIndex(where: { $0.id == id }) else { return }
        stages[index].accepted = true
    }
}
