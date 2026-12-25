import Foundation
import GRDB

/// A project's tasks and their histories.
public struct TaskStore: Sendable {
    let writer: any DatabaseWriter

    public func relatedTasks(_ query: String, projectID: UUID, excluding: UUID) throws -> [HistoryHit] {
        try HistorySearch(writer: writer).search(String(query.prefix(256)), limit: 8, projectID: projectID, excluding: excluding)
    }

    /// Reuse only the lead's closing report. Reopening or reassigning invalidates
    /// the acceptance. No extra copy survives removal of the source task.
    public func acceptedReports(for ids: [UUID], projectID: UUID) throws -> [UUID: String] {
        try writer.read { db in
            var reports: [UUID: String] = [:]
            for id in ids.prefix(8) {
                guard let task = try ProjectTask.fetchOne(db, key: id), task.projectID == projectID,
                      task.status == .done, task.source == .user, let lead = task.createdByLead,
                      let parentID = task.parentID, let parent = try ProjectTask.fetchOne(db, key: parentID),
                      parent.projectID == projectID, parent.assignee == lead else { continue }
                let recent = try Self.recent(id, count: 4, db: db)
                guard recent.count >= 2, case .status(.done) = recent.last,
                      case .turn(lead, "", let report, _, nil, _) = recent[recent.count - 2],
                      !report.isEmpty else { continue }
                if task.assignee != lead {
                    guard recent.count == 4, case .status(.review) = recent[1],
                          case .turn(let author, _, let answer, _, nil, _) = recent[0],
                          author == task.assignee, !answer.isEmpty else { continue }
                }
                reports[id] = report
            }
            return reports
        }
    }

    /// Whether a task done here was reopened in its tracker: its state there changed since it was last read, or —
    /// for a tracker without states — it was marked done here a while ago. A Done just pressed is still on its
    /// way to the tracker, which shows the item open until then.
    static func reopenedInTracker(_ task: ProjectTask, state: String?, db: Database) throws -> Bool {
        if let state, let known = task.trackerState { return state != known }
        // Closed by the tracker itself, not here: open again there is reopened, whenever it is seen.
        let lastDone = try String.fetchOne(db, sql: """
            SELECT kind FROM taskEntry WHERE taskID = ? AND (kind LIKE '%"status"%done%' OR kind LIKE '%"closedInTracker"%'
                OR kind LIKE '%"closedWithGoal"%')
            ORDER BY at DESC, rowid DESC LIMIT 1
            """, arguments: [task.id])
        if lastDone?.contains("\"closedInTracker\"") == true { return true }
        let done = try Date.fetchOne(db, sql: """
            SELECT MAX(at) FROM taskEntry WHERE taskID = ? AND (kind LIKE '%"status"%done%' OR kind LIKE '%"closedWithGoal"%')
            """, arguments: [task.id])
        return done.map { Date().timeIntervalSince($0) > reopenAfter } ?? true
    }

    /// How long a task done here waits before an open item in a tracker without states counts as reopened.
    static let reopenAfter: TimeInterval = 600

    /// Whether a task a comment brought back from Done stays open though its item is still closed: nothing closed
    /// it since, and the item's state in the tracker (where it has one) is the one it was in then.
    static func keptOpenByComment(_ task: ProjectTask, state: String?, db: Database) throws -> Bool {
        let last = try TaskEntry.fetchOne(db, sql: """
            SELECT * FROM taskEntry WHERE taskID = ? AND (kind LIKE '%"closedInTracker"%' OR kind LIKE '%"reopenedByComment"%')
            ORDER BY at DESC, rowid DESC LIMIT 1
            """, arguments: [task.id])
        guard case .reopenedByComment(_, _, let then) = last?.kind else { return false }
        return state == nil || then == nil || state == then
    }

    /// Notes whether a task's item is the user's own in the tracker, read apart from a sync: a done task whose item
    /// is given to someone else and later back goes back to the queue then.
    public func noteMine(_ mine: Bool, of id: ProjectTask.ID) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id), task.trackerMine != mine else { return }
            task.trackerMine = mine
            try task.update(db)
        }
    }

    /// Notes a task's item's state in the tracker, read apart from a sync; when the task changed stays as it was.
    public func noteTrackerState(_ state: String, of id: ProjectTask.ID) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id), task.trackerState != state else { return }
            task.trackerState = state
            try task.update(db)
        }
    }

    @discardableResult
    public func add(_ task: ProjectTask) throws -> ProjectTask {
        try writer.write { db in try task.insertAndFetch(db) }
    }

    /// The project's tasks, newest first.
    public func tasks(in projectID: Project.ID) throws -> [ProjectTask] {
        try writer.read { db in try Self.tasks(in: projectID).fetchAll(db) }
    }

    /// Saves title, details, status and assignee, and when they changed.
    public func update(_ task: ProjectTask) throws {
        try writer.write { db in
            var task = task
            task.updatedAt = .now
            try task.update(db)
        }
    }

    /// The task's title and description as the user wrote them; a task from a tracker keeps them from then on.
    public func rename(_ id: ProjectTask.ID, title: String, details: String) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id) else { return }
            task.title = title
            task.details = details
            task.updatedAt = .now
            try task.update(db)
        }
    }

    /// Ties a task written here to the item just made for it in a source's tracker: from then on it is that item's
    /// task, synced with it like the ones the source brought, and its history says where it went.
    public func link(_ id: ProjectTask.ID, to source: UUID, reference: String, url: String, details: String,
                     tracker: String, assignee: String?) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id) else { return }
            task.source = .item(source: source, reference: reference, url: url)
            task.details = details
            task.updatedAt = .now
            try task.update(db)
            try TaskEntry(taskID: id, kind: .createdInTracker(tracker: tracker, reference: reference, assignee: assignee)).insert(db)
        }
    }

    /// Sets the status, recording the change in the task's history; nothing happens if it is already so. A task
    /// done closes the tasks under it, down every level; they are returned.
    @discardableResult
    public func setStatus(_ status: TaskStatus, of id: ProjectTask.ID) throws -> [ProjectTask] {
        try transition(status, of: id)?.closed ?? []
    }

    public enum StatusOrigin: Sendable { case user, opened, agent, lead }

    public struct StatusChange: Sendable {
        public let closed: [ProjectTask]
        public let paused: [ProjectTask]
    }

    public struct UnfinishedTasks: LocalizedError {
        public let tasks: [ProjectTask]
        public var errorDescription: String? {
            "Not done: " + tasks.map { "“\($0.title)” (\($0.status.rawValue))" }.joined(separator: ", ")
                + ". Say what is left. The user can close the task."
        }
    }

    /// Check blockers and write the entire branch in one transaction. Only explicit pauses stop agents.
    public func transition(_ status: TaskStatus, of id: UUID, origin: StatusOrigin = .user,
                           activeSessions: Set<UUID> = []) throws -> StatusChange? {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id), task.status != status else { return nil }
            if origin == .opened, task.status != .queued || status != .review { return nil }
            if status == .done, origin != .user {
                // Automatic completion has dedicated paths that verify the evidence in this transaction.
                throw UnfinishedTasks(tasks: [task])
            }
            try Self.recordStatus(status, task: &task, db: db)
            var paused: [ProjectTask] = []
            if status.putsAside, origin != .opened {
                for var child in try Self.activeDescendants(of: id, db: db)
                where child.status == .running || activeSessions.contains(child.id) {
                    try Self.recordStatus(.queued, task: &child, db: db)
                    paused.append(child)
                }
            }
            let closed = status == .done ? try Self.closeSubtasks(of: task, db: db) : []
            return StatusChange(closed: closed, paused: paused)
        }
    }

    private static func recent(_ id: UUID, count: Int, db: Database) throws -> [TaskEntry.Kind] {
        try TaskEntry.filter(Column("taskID") == id)
            .order(Column("at").desc, Column("rowid").desc).limit(count)
            .fetchAll(db).reversed().map(\.kind)
    }

    private static func ready(_ id: UUID, db: Database) throws -> Bool {
        guard try allSubtasks(of: id, db: db).allSatisfy({ $0.status == .done }) else { return false }
        return try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM taskDependency d JOIN task t ON t.id = d.prerequisite
            WHERE d.taskID = ? AND t.status != 'done'
            """, arguments: [id]) == 0
    }

    /// Only a completed turn of the current assignee can submit internal work for review.
    public func submitForReview(_ id: UUID, lead: String) throws -> Bool {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id), task.status == .running,
                  task.createdByLead == lead, task.source == .user, let parentID = task.parentID,
                  let parent = try ProjectTask.fetchOne(db, key: parentID), parent.assignee == lead,
                  parent.status != .done, !parent.status.putsAside, parent.projectID == task.projectID,
                  let last = try Self.recent(id, count: 1, db: db).last,
                  case .turn(let agent, _, let answer, _, nil, _) = last,
                  agent == task.assignee, agent != lead, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  try Self.ready(id, db: db) else { return false }
            try Self.recordStatus(.review, task: &task, db: db)
            return true
        }
    }

    /// The lead's acceptance and the executor's report must belong to this assignment.
    public func finishAfterDeployment(_ id: UUID, deployment: UUID, lead: String, verification: String) throws -> Bool {
        let summary = verification.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty, lead != "devops" else { return false }
        return try writer.write { db in
            guard var goal = try ProjectTask.fetchOne(db, key: id), goal.parentID == nil,
                  goal.assignee == lead, goal.status == .running,
                  let child = try ProjectTask.fetchOne(db, key: deployment), child.parentID == id,
                  child.createdByLead == lead, child.source == .user, child.projectID == goal.projectID,
                  child.assignee == "devops", child.status == .done, try Self.ready(id, db: db) else { return false }
            let history = try Self.recent(deployment, count: 4, db: db)
            guard history.count == 4, case .turn("devops", _, let report, _, nil, _) = history[0],
                  !report.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  case .status(.review) = history[1], case .turn(let reviewer, "", _, _, nil, _) = history[2],
                  reviewer == lead, case .status(.done) = history[3] else { return false }
            try TaskEntry(taskID: id, kind: .turn(agentID: lead, prompt: "", answer: summary, steps: [], error: nil)).insert(db)
            try Self.recordStatus(.done, task: &goal, db: db)
            return true
        }
    }

    /// Recording a lead's own result or acceptance completes just that child.
    public func recordLeadResult(_ result: String, for id: UUID, goal: UUID, lead: String) throws -> Bool {
        let report = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !report.isEmpty, !lead.isEmpty else { return false }
        return try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id),
                  task.parentID == goal, task.createdByLead == lead, task.source == .user,
                  let parent = try ProjectTask.fetchOne(db, key: goal), parent.projectID == task.projectID,
                  parent.assignee == lead, parent.status != .done,
                  try Self.ready(id, db: db) else { return false }
            if let executor = task.assignee {
                let history = try Self.recent(id, count: 2, db: db)
                guard task.status == .review, history.count == 2, case .status(.review) = history[1],
                      case .turn(let author, _, let answer, _, nil, _) = history[0],
                      author == executor, executor != lead, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            } else {
                guard task.status == .queued || task.status == .review else { return false }
                task.assignee = lead
            }
            try TaskEntry(taskID: id, kind: .turn(agentID: lead, prompt: "", answer: report, steps: [], error: nil)).insert(db)
            try Self.recordStatus(.done, task: &task, db: db)
            return true
        }
    }

    private static func recordStatus(_ status: TaskStatus, task: inout ProjectTask, db: Database) throws {
        task.status = status
        task.updatedAt = .now
        try task.update(db)
        try TaskEntry(taskID: task.id, kind: .status(status)).insert(db)
    }

    /// UNION terminates even if a legacy parent chain contains a cycle.
    private static func activeDescendants(of id: UUID, db: Database) throws -> [ProjectTask] {
        try ProjectTask.fetchAll(db, sql: """
            WITH RECURSIVE branch(id) AS (
                SELECT id FROM task WHERE parentID = ?
                UNION SELECT task.id FROM task JOIN branch ON task.parentID = branch.id
            )
            SELECT task.* FROM task JOIN branch USING (id)
            WHERE task.id != ? AND task.status IN (?, ?) ORDER BY task.createdAt, task.rowid
            """, arguments: [id, id, TaskStatus.running.rawValue, TaskStatus.waiting.rawValue])
    }

    public func activeDescendants(of id: UUID) throws -> [ProjectTask] {
        try writer.read { try Self.activeDescendants(of: id, db: $0) }
    }

    /// The tasks under a done one, at every level, done with it (the user, 2026-12-16: "if the main task is done,
    /// the subtask automatically"); each one's history says why. Returns those it closed.
    static func closeSubtasks(of goal: ProjectTask, db: Database) throws -> [ProjectTask] {
        var closed: [ProjectTask] = []
        var parents = [goal]
        var seen: Set<ProjectTask.ID> = [goal.id]
        while let parent = parents.popLast() {
            for var child in try ProjectTask.filter(Column("parentID") == parent.id).fetchAll(db) where seen.insert(child.id).inserted {
                parents.append(child)
                guard child.status != .done else { continue }
                child.status = .done
                child.updatedAt = .now
                try child.update(db)
                try TaskEntry(taskID: child.id, kind: .closedWithGoal(goal: parent.title)).insert(db)
                closed.append(child)
            }
        }
        return closed
    }

    /// Tasks left running when AI Studio quit have nobody working on them any more: they wait for the user,
    /// who carries them on by writing to the agent. Returns how many there were.
    @discardableResult
    public func interruptRunning(in projectID: Project.ID) throws -> Int {
        try writer.write { db in
            // An agent's: one a person works on in the tracker ("В разработке") runs on without AI Studio.
            let stale = try ProjectTask.filter(Column("projectID") == projectID && Column("status") == TaskStatus.running.rawValue
                                               && (Column("assignee") != nil || Column("trackerState") == nil)).fetchAll(db)
            for var task in stale {
                task.status = .waiting
                task.updatedAt = .now
                try task.update(db)
                try TaskEntry(taskID: task.id, kind: .status(.waiting)).insert(db)
            }
            return stale.count
        }
    }


    /// Gives the task to `agent`, recording the hand-off with its note.
    public func handOff(_ id: ProjectTask.ID, to agent: String, note: String) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id) else { return }
            try TaskEntry(taskID: id, kind: .handOff(from: task.assignee, to: agent, note: note)).insert(db)
            task.assignee = agent
            task.updatedAt = .now
            try task.update(db)
        }
    }

    public func queuedWork(for id: UUID) throws -> Data? {
        try writer.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM taskQueue WHERE taskID = ?", arguments: [id])
        }
    }

    public func saveQueuedWork(_ data: Data?, for id: UUID) throws {
        try writer.write { db in
            if let data {
                try db.execute(sql: "INSERT OR REPLACE INTO taskQueue(taskID, payload) SELECT id, ? FROM task WHERE id = ?", arguments: [data, id])
            } else {
                try db.execute(sql: "DELETE FROM taskQueue WHERE taskID = ?", arguments: [id])
            }
        }
    }

    public struct Draft: Codable, Sendable, Equatable {
        public let text: String
        public let files: [URL]
        public init(text: String, files: [URL]) {
            self.text = text
            self.files = files
        }
    }

    public func interruptedDraft(for id: UUID) throws -> Draft? {
        try writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT prompt, draft FROM pendingPrompt WHERE taskID = ?", arguments: [id]) else { return nil }
            guard let data: Data = row["draft"] else { return Draft(text: row["prompt"], files: []) }
            return try JSONDecoder().decode(Draft.self, from: data)
        }
    }

    public func stagePrompt(_ prompt: String, for id: UUID, draft: Draft? = nil) throws {
        let data = try draft.map { try JSONEncoder().encode($0) }
        try writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO pendingPrompt(taskID, prompt, draft) VALUES (?, ?, ?)", arguments: [id, prompt, data])
        }
    }

    public func pendingPrompt(for id: UUID) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT prompt FROM pendingPrompt WHERE taskID = ?", arguments: [id])
        }
    }

    public func append(_ entry: TaskEntry) throws {
        try writer.write { db in
            try entry.insert(db)
            if case .turn(_, let prompt, _, _, _, _) = entry.kind {
                try db.execute(sql: "DELETE FROM pendingPrompt WHERE taskID = ? AND (prompt = ? OR instr(?, prompt || char(10) || char(10) || '+ ') = 1)",
                               arguments: [entry.taskID, prompt, prompt])
            }
            if var task = try ProjectTask.fetchOne(db, key: entry.taskID) {
                task.updatedAt = .now
                try task.update(db)
            }
        }
    }

    /// Moves an entry to the time it really happened: a tracker's comment read before its time was taken.
    public func retime(_ id: TaskEntry.ID, at date: Date) throws {
        try writer.write { db in
            guard var entry = try TaskEntry.fetchOne(db, key: id) else { return }
            entry.at = date
            try entry.update(db)
        }
    }

    /// Puts another kind in an entry: a tracker's comment edited there, or read again better.
    public func rewrite(_ id: TaskEntry.ID, as kind: TaskEntry.Kind) throws {
        try writer.write { db in
            guard var entry = try TaskEntry.fetchOne(db, key: id) else { return }
            entry.kind = kind
            try entry.update(db)
        }
    }

    public func entries(of id: ProjectTask.ID) throws -> [TaskEntry] {
        try writer.read { db in try Self.entries(of: id).fetchAll(db) }
    }

    /// The tasks a goal was split into, oldest first.
    /// Every task under this one, at every level, each after its parent.
    public func allSubtasks(of id: ProjectTask.ID) throws -> [ProjectTask] {
        try writer.read { try Self.allSubtasks(of: id, db: $0) }
    }

    private static func allSubtasks(of id: ProjectTask.ID, db: Database) throws -> [ProjectTask] {
        let rows = try ProjectTask.fetchAll(db, sql: """
            WITH RECURSIVE descendants(id, projectID) AS (
                SELECT id, projectID FROM task WHERE id = ?
                UNION SELECT t.id, t.projectID FROM task t JOIN descendants d
                ON t.parentID = d.id AND t.projectID = d.projectID
            )
            SELECT * FROM task WHERE id IN (SELECT id FROM descendants) AND id != ? ORDER BY createdAt, rowid
            """, arguments: [id, id])
        let children = Dictionary(grouping: rows, by: \.parentID)
        var found = children[id] ?? []
        var next = 0
        while next < found.count {
            let parent = found[next].id
            found.append(contentsOf: children[parent] ?? [])
            next += 1
        }
        return found
    }

    public func answerCount(in ids: [UUID]) throws -> Int {
        try writer.read { db in
            try TaskEntry.filter(ids.contains(Column("taskID")))
                .filter(sql: "json_type(CAST(kind AS TEXT), '$.turn') = 'object'").fetchCount(db)
        }
    }

    public func subtasks(of id: ProjectTask.ID) throws -> [ProjectTask] {
        try writer.read { db in try ProjectTask.filter(Column("parentID") == id).order(Column("createdAt"), Column("rowid")).fetchAll(db) }
    }

    public func goalID(for task: ProjectTask) throws -> UUID {
        var current = task
        var seen = Set<UUID>()
        while let parent = current.parentID, seen.insert(parent).inserted,
              let next = try self.task(parent), next.projectID == task.projectID {
            current = next
        }
        return current.id
    }

    public func task(_ id: ProjectTask.ID) throws -> ProjectTask? {
        try writer.read { db in try ProjectTask.fetchOne(db, key: id) }
    }

    public struct RemovedTask: Sendable {
        public let id: UUID
        public let worktree: (branch: String, folders: [String: String])?
    }

    /// Returns nil without deleting anything if the branch changed during confirmation.
    @discardableResult
    public func remove(_ id: ProjectTask.ID, expectingSubtasks expected: Set<UUID>? = nil) throws -> [RemovedTask]? {
        try writer.write { db in
            guard let root = try ProjectTask.fetchOne(db, key: id) else { return [] }
            let children = try Self.allSubtasks(of: id, db: db)
            if let expected, expected != Set(children.map(\.id)) { return nil }

            // Delete leaves first so ON DELETE SET NULL never promotes a child onto the board.
            var removed: [RemovedTask] = []
            for task in ([root] + children).reversed() {
                let worktree = try Self.entries(of: task.id)
                    .filter(sql: "json_type(CAST(kind AS TEXT), '$.worktree') = 'object'")
                    .fetchAll(db).worktree
                removed.append(RemovedTask(id: task.id, worktree: worktree))
                if case .item(let source, let reference, _) = task.source {
                    try db.execute(sql: "INSERT OR REPLACE INTO dismissedItem (sourceID, reference, at) VALUES (?, ?, ?)",
                                   arguments: [source.uuidString, reference, Date.now])
                }
                try ProjectTask.deleteOne(db, key: task.id)
            }
            return removed
        }
    }

    /// The references of a source's items whose tasks were deleted here.
    public func dismissed(from source: TaskSourceConfig.ID) throws -> Set<String> {
        try writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT reference FROM dismissedItem WHERE sourceID = ?", arguments: [source.uuidString]))
        }
    }

    /// Fetch only the latest turn's error flag, without loading conversations into the sidebar.
    public func failedTurns(in ids: [UUID]) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            let query: SQL = """
                SELECT id FROM task WHERE id IN \(ids) AND (
                    SELECT json_extract(CAST(kind AS TEXT), '$.turn.error') IS NOT NULL
                    FROM taskEntry WHERE taskID = task.id AND json_type(CAST(kind AS TEXT), '$.turn') = 'object'
                    ORDER BY at DESC, rowid DESC LIMIT 1
                )
                """
            return Set(try SQLRequest<UUID>(literal: query).fetchAll(db))
        }
    }

    /// The project's tasks now and after every change, newest first.
    public func changes(in projectID: Project.ID) -> AsyncValueObservation<[ProjectTask]> {
        ValueObservation.tracking { db in try Self.tasks(in: projectID).fetchAll(db) }.values(in: writer)
    }

    /// A task's history now and after every change to it, in order. Any write to the table wakes the observation —
    /// GRDB can't tell one task's rows from another's — so it first reads a mark of this task's rows (how many, the
    /// last, their edit revisions) and reads and hands on the entries only when that moved: an agent
    /// writing one task's history no longer has every open task read and drawn again.
    public func entryChanges(of id: ProjectTask.ID) -> AsyncThrowingStream<[TaskEntry], any Error> {
        let last = EntriesMark()
        let observation = ValueObservation.tracking { db -> MarkedEntries in
            let mark = try String.fetchOne(db, sql: """
                SELECT COUNT(*) || ':' || IFNULL(MAX(rowid), 0) || ':' || IFNULL(SUM(revision), 0)
                FROM taskEntry WHERE taskID = ?
                """, arguments: [id]) ?? ""
            if let kept = last.entries(at: mark) { return MarkedEntries(mark: mark, entries: kept) }
            let entries = try Self.entries(of: id).fetchAll(db)
            last.keep(entries, at: mark)
            return MarkedEntries(mark: mark, entries: entries)
        }.removeDuplicates()
        let values = observation.values(in: writer)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in values { continuation.yield(value.entries) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Task sources

    /// The project's tasks from `source` by their item's reference.
    public func tasks(from source: TaskSourceConfig.ID, in projectID: Project.ID) throws -> [String: ProjectTask] {
        var found: [String: ProjectTask] = [:]
        for task in try tasks(in: projectID) {
            if case .item(let id, let reference, _) = task.source, id == source { found[reference] = task }
        }
        return found
    }

    /// Removes the tasks brought in by sources the project no longer has, as long as nobody worked on them: no
    /// agent took one, it is queued or done, has no subtasks, and its history is only the tracker's comments and
    /// status changes. Returns how many went.
    @discardableResult
    public func removeLeftovers(in projectID: Project.ID, keeping sources: Set<TaskSourceConfig.ID>) throws -> Int {
        try writer.write { db in
            let tasks = try Self.tasks(in: projectID).fetchAll(db)
            let parents = Set(tasks.compactMap(\.parentID))
            var removed = 0
            for task in tasks {
                guard case .item(let source, _, _) = task.source, !sources.contains(source), task.assignee == nil,
                      task.status == .queued || task.status == .done, !parents.contains(task.id) else { continue }
                let worked = try Self.entries(of: task.id).fetchAll(db).contains { entry in
                    switch entry.kind {
                    case .status, .trackerComment: false
                    default: true
                    }
                }
                guard !worked else { continue }
                try ProjectTask.deleteOne(db, key: task.id)
                removed += 1
            }
            return removed
        }
    }

    /// Brings the project's tasks in step with a source's items: a new open item becomes a queued task (the caller
    /// gives it to the source's agent); a changed one updates its task; a closed one's task is done; a reopened
    /// one's is queued again. Items not given are left alone. `status` maps an item's state in its tracker to a
    /// status: a new task starts in it, and a task takes it when the state changes there — not otherwise, so what
    /// the user set in AI Studio stands — unless an agent is working on it.
    ///
    /// `followsStatus` off (the source's "Move the item with the task's status" not turned on — the user,
    /// 2026-12-15): the tracker sets no status here at all — no Done when the item closes, no Queued when it
    /// reopens or comes back to the user, no state mapped — and new tasks start queued.
    @discardableResult
    public func sync(_ items: [SourceItem], from source: TaskSourceConfig, in projectID: Project.ID, followsStatus: Bool = true,
                     jiraDoneState: String? = nil,
                     restoring: Set<String> = [], status: (SourceItem) -> TaskStatus? = { _ in nil }) throws -> SourceSyncResult {
        try writer.write { db in
            var result = SourceSyncResult()
            var known: [String: ProjectTask] = [:]
            for task in try Self.tasks(in: projectID).fetchAll(db) {
                if case .item(let id, let reference, _) = task.source, id == source.id { known[reference] = task }
            }
            let dismissed = Set(try String.fetchAll(db, sql: "SELECT reference FROM dismissedItem WHERE sourceID = ?", arguments: [source.id.uuidString]))
            for item in items {
                if let task = known[item.reference], item.isCancelled,
                   case let subtree = [task] + (try Self.allSubtasks(of: task.id, db: db)),
                   !subtree.contains(where: { $0.assignee != nil && $0.status == .running }) {
                    // Cancelled in its tracker: gone from the project at once, with its history and its subtasks —
                    // leaves first, so ON DELETE SET NULL never promotes one onto the board. One an agent is
                    // working on now (or a subtask of it) stays until it stops, as done.
                    for gone in subtree.reversed() {
                        let own = try Self.entries(of: gone.id)
                            .filter(sql: "json_type(CAST(kind AS TEXT), '$.worktree') = 'object'")
                            .fetchAll(db).worktree
                        result.cancelledTasks.append(CancelledTask(id: gone.id, branch: own?.branch, folders: own?.folders ?? [:]))
                        try TaskEntry.filter(Column("taskID") == gone.id).deleteAll(db)
                        _ = try gone.delete(db)
                    }
                    result.cancelled += 1
                } else if var task = known[item.reference] {
                    var changed = false
                    let wasDone = task.status == .done
                    let wasMine = task.trackerMine
                    if let mine = item.isMine, mine != task.trackerMine {
                        task.trackerMine = mine
                        changed = true
                    }
                    // The tracker's title and description, unless the user wrote the task's own here.
                    let ownTitle = task.trackerTitle.map { $0 != task.title } ?? false
                    let ownDetails = task.trackerDetails.map { $0 != task.details } ?? false
                    if (!ownTitle && task.title != item.title) || (!ownDetails && task.details != item.details) {
                        if !ownTitle { task.title = item.title }
                        if !ownDetails { task.details = item.details }
                        changed = true
                        result.updated += 1
                    }
                    if task.trackerTitle != item.title || task.trackerDetails != item.details {
                        task.trackerTitle = item.title
                        task.trackerDetails = item.details
                        changed = true
                    }
                    if case .jira = source.kind, followsStatus, !item.isOpen, let done = jiraDoneState,
                       !done.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       item.state?.caseInsensitiveCompare(done) == .orderedSame,
                       task.status != .done, task.status != .running || task.assignee == nil,
                       try Self.ready(task.id, db: db), try !Self.keptOpenByComment(task, state: item.state, db: db) {
                        task.status = .done
                        try TaskEntry(taskID: task.id, kind: .closedInTracker(tracker: source.tracker)).insert(db)
                        changed = true
                        result.closed += 1
                    } else if followsStatus, item.isOpen, task.status == .done, item.isMine != false,
                              try Self.reopenedInTracker(task, state: item.state, db: db) || (item.isMine == true && wasMine == false) {
                        // Reopened there, or given back to the user: someone else's item stays done here.
                        task.status = .queued
                        try TaskEntry(taskID: task.id, kind: .status(.queued)).insert(db)
                        changed = true
                        result.reopened += 1
                    }
                    if let state = item.state, state != task.trackerState {
                        task.trackerState = state
                        changed = true
                        let agentWorks = task.assignee != nil && (task.status == .running || task.status == .waiting)
                        if item.isOpen, !agentWorks, !(wasDone && item.isMine == false), followsStatus, let mapped = status(item), mapped != .done,
                           mapped != task.status {
                            task.status = mapped
                            try TaskEntry(taskID: task.id, kind: .status(mapped)).insert(db)
                        }
                    }
                    if changed {
                        task.updatedAt = .now
                        try task.update(db)
                    }
                } else if item.isOpen, !item.isCancelled {
                    let wasDismissed = dismissed.contains(item.reference)
                    guard !wasDismissed || restoring.contains(item.reference) else { continue }
                    let mapped = followsStatus ? status(item).flatMap { $0 == .done ? nil : $0 } : nil
                    let task = ProjectTask(
                        projectID: projectID, title: item.title, details: item.details, status: mapped ?? .queued,
                        source: .item(source: source.id, reference: item.reference, url: item.url), trackerState: item.state,
                        trackerMine: item.isMine, trackerTitle: item.title, trackerDetails: item.details
                    )
                    try task.insert(db)
                    known[item.reference] = task
                    if wasDismissed {
                        try db.execute(sql: "DELETE FROM dismissedItem WHERE sourceID = ? AND reference = ?",
                                       arguments: [source.id.uuidString, item.reference])
                        result.restored.insert(task.id)
                    } else {
                        result.created.append(task)
                    }
                }
            }
            return result
        }
    }

    private static func tasks(in projectID: Project.ID) -> QueryInterfaceRequest<ProjectTask> {
        ProjectTask.filter(Column("projectID") == projectID).order(Column("createdAt").desc, Column("rowid").desc)
    }

    private static func entries(of id: ProjectTask.ID) -> QueryInterfaceRequest<TaskEntry> {
        TaskEntry.filter(Column("taskID") == id).order(Column("at"), Column("rowid"))
    }
}

/// A task's entries with the mark they were read at; equal when the marks are.
struct MarkedEntries: Equatable, Sendable {
    let mark: String
    let entries: [TaskEntry]

    static func == (a: Self, b: Self) -> Bool { a.mark == b.mark }
}

/// The entries an observation last read, kept to hand back while their mark stays.
final class EntriesMark: @unchecked Sendable {
    private let lock = NSLock()
    private var mark: String?
    private var kept: [TaskEntry] = []

    func entries(at mark: String) -> [TaskEntry]? {
        lock.withLock { self.mark == mark ? kept : nil }
    }

    func keep(_ entries: [TaskEntry], at mark: String) {
        lock.withLock {
            self.mark = mark
            kept = entries
        }
    }
}
