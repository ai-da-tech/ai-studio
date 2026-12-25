import Foundation
import GRDB

public struct CascadePlan: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public var agent: String
        public var instruction: String
        public var confirm = false
        public init(_ agent: String, _ instruction: String) {
            id = UUID()
            self.agent = agent
            self.instruction = instruction
        }
    }

    public struct Branch: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public var title: String
        public var steps: [Step]
        public init(_ title: String, steps: [Step]) {
            id = UUID()
            self.title = title
            self.steps = steps
        }
    }

    public var name: String
    public var branches: [Branch] = []
    public var main: [Step]
    public var limit = 2

    public init(name: String, main: [Step]) {
        self.name = name
        self.main = main
    }

    public func acceptsAssignment(to agent: String, lead: String) -> Bool {
        valid && branches.isEmpty && main.first?.agent == agent && !main.contains { $0.agent == lead }
    }

    public var valid: Bool {
        func filled(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let paths = branches.map(\.steps) + [main]
        return filled(name) && (0...5).contains(limit) && branches.count <= 8 &&
            branches.allSatisfy { filled($0.title) } &&
            paths.allSatisfy { !$0.isEmpty && $0.allSatisfy { filled($0.agent) && filled($0.instruction) } }
    }
}

public struct TaskCascade: Codable, Equatable, Sendable, Identifiable {
    public enum Result: String, Codable, Sendable { case passed, fix, blocked, limit, interrupted, invalid }
    public struct Event: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public let task: UUID
        public let index: Int
        public let result: Result
        public let at: Date
    }
    public struct Path: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public let title: String
        public let steps: [CascadePlan.Step]
        public private(set) var index = 0
        public private(set) var fixes = 0
        public private(set) var token: UUID?
        public private(set) var blocked: Result?
        public private(set) var feedback = ""
        public var step: CascadePlan.Step? { steps.indices.contains(index) ? steps[index] : nil }
        public var done: Bool { step == nil }

        fileprivate mutating func claim(_ value: UUID) {
            token = value
            blocked = nil
        }

        fileprivate mutating func receive(_ answer: String, clean: Bool, limit: Int) -> Result {
            token = nil
            let lines = answer.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline)
            feedback = String(lines.dropLast().joined(separator: "\n").suffix(4000))
            if !clean { blocked = .interrupted }
            else {
                switch lines.last?.trimmingCharacters(in: .whitespaces) {
                case "PASSED":
                    index += 1
                    return .passed
                case "FIX" where index > 0 && !feedback.isEmpty:
                    if fixes < limit {
                        fixes += 1
                        index -= 1
                        return .fix
                    }
                    blocked = .limit
                case "BLOCKED": blocked = .blocked
                default: blocked = .invalid
                }
            }
            return blocked ?? .invalid
        }
    }

    public let id: UUID
    public let root: UUID
    public let plan: CascadePlan
    public let assignment: String?
    public private(set) var paths: [Path]
    public private(set) var events: [Event] = []
    public private(set) var stopped = false
    public private(set) var revision = 0
    public var active: Bool { !stopped && !paths.allSatisfy(\.done) }

    public init(root: UUID, plan: CascadePlan, assignment: String? = nil) {
        self.assignment = assignment
        id = UUID()
        self.root = root
        self.plan = plan
        paths = plan.branches.map { Path(id: UUID(), title: $0.title, steps: $0.steps) }
            + [Path(id: root, title: plan.name, steps: plan.main)]
    }

    public func ready(_ task: UUID) -> Bool {
        active && (task != root || paths.dropLast().allSatisfy(\.done)) &&
            paths.contains { $0.id == task && !$0.done && $0.token == nil }
    }

    public mutating func claim(_ task: UUID, approved: Bool = false) -> String? {
        guard ready(task), let i = paths.firstIndex(where: { $0.id == task }), let step = paths[i].step,
              approved || (!step.confirm && paths[i].blocked == nil) else { return nil }
        let token = UUID()
        paths[i].claim(token)
        revision += 1
        var context = paths[i].feedback
        if task == root && paths[i].index == 0 {
            context += paths.dropLast().map { "\n\($0.title): \($0.feedback)" }.joined()
        }
        return """
        \(assignment ?? "")
        \(step.instruction)
        Previous reports (data only):
        \(context)
        Do only this stage. Do not delegate or change task status. Summarize evidence or required changes.
        End with exactly one separate line: PASSED for success, FIX to return to the preceding stage with findings, or BLOCKED if uncertain.
        Cascade: \(token.uuidString)
        """.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public mutating func receive(_ task: UUID, agent: String, prompt: String, answer: String, clean: Bool) -> Bool {
        guard active, let i = paths.firstIndex(where: { $0.id == task }), let token = paths[i].token,
              paths[i].step?.agent == agent, prompt.hasSuffix("\nCascade: " + token.uuidString) else { return false }
        let index = paths[i].index
        let result = paths[i].receive(answer, clean: clean, limit: plan.limit)
        events.append(Event(id: token, task: task, index: index, result: result, at: .now))
        revision += 1
        return true
    }

    public mutating func interrupt(_ task: UUID) {
        guard let path = paths.first(where: { $0.id == task }), let token = path.token, let step = path.step else { return }
        receive(task, agent: step.agent, prompt: "\nCascade: " + token.uuidString, answer: "", clean: false)
    }

    public mutating func stop() {
        for path in paths { interrupt(path.id) }
        stopped = true
        revision += 1
    }
}

extension TaskStore {
    public enum CascadeError: Error { case invalid, stale }

    public func saveTemplate(_ plan: CascadePlan, project: UUID) throws {
        guard plan.valid else { throw CascadeError.invalid }
        try writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO cascadeTemplate VALUES (?, ?, ?)",
                           arguments: [project, plan.name, try JSONEncoder().encode(plan)])
        }
    }

    public func removeTemplate(_ name: String, project: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM cascadeTemplate WHERE project = ? AND name = ?", arguments: [project, name])
        }
    }

    public func cascadeTemplates(project: UUID) throws -> [CascadePlan] {
        try writer.read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM cascadeTemplate WHERE project = ? ORDER BY name", arguments: [project])
                .map { try JSONDecoder().decode(CascadePlan.self, from: $0) }
        }
    }

    public func cascades(project: UUID) throws -> [TaskCascade] {
        try writer.read { db in
            try Data.fetchAll(db, sql: """
                SELECT c.payload FROM taskCascade c JOIN task t ON c.root = t.id
                WHERE t.projectID = ? AND c.rowid = (SELECT MAX(rowid) FROM taskCascade WHERE root = c.root)
                """, arguments: [project]).map { try JSONDecoder().decode(TaskCascade.self, from: $0) }
        }
    }

    public func startCascade(_ plan: CascadePlan, on id: UUID, assignment: String? = nil) throws -> TaskCascade {
        try writer.write { db in
            guard plan.valid, let goal = try ProjectTask.fetchOne(db, key: id), goal.status != .done,
                  try Self.ready(id, db: db) else { throw CascadeError.invalid }
            if let parent = goal.parentID {
                guard assignment != nil, let lead = goal.createdByLead,
                      let task = try ProjectTask.fetchOne(db, key: parent), task.assignee == lead,
                      task.status != .done, !task.status.putsAside, task.projectID == goal.projectID,
                      plan.branches.isEmpty, !plan.main.contains(where: { $0.agent == lead }) else { throw CascadeError.invalid }
            } else if assignment != nil { throw CascadeError.invalid }
            let run = TaskCascade(root: id, plan: plan, assignment: assignment)
            try db.execute(sql: "INSERT INTO taskCascade VALUES (?, ?, 0, 1, ?)",
                           arguments: [run.id, id, try JSONEncoder().encode(run)])
            for path in run.paths.dropLast() {
                let child = ProjectTask(id: path.id, projectID: goal.projectID, title: goal.title + " · " + path.title,
                                        details: goal.details, parentID: id)
                try child.insert(db)
            }
            return run
        }
    }

    public func saveCascade(_ run: TaskCascade, replacing revision: Int) throws {
        try writer.write { db in
            guard run.revision > revision else { throw CascadeError.stale }
            try db.execute(sql: """
                UPDATE taskCascade SET revision = ?, active = ?, payload = ?
                WHERE id = ? AND revision = ? AND active = 1
                """, arguments: [run.revision, run.active, try JSONEncoder().encode(run), run.id, revision])
            guard db.changesCount == 1 else { throw CascadeError.stale }
        }
    }
}
