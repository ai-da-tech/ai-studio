import Foundation
import GRDB

/// A project's tasks and their histories.
public struct TaskStore: Sendable {
    let writer: any DatabaseWriter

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

    /// Sets the status, recording the change in the task's history; nothing happens if it is already so.
    public func setStatus(_ status: TaskStatus, of id: ProjectTask.ID) throws {
        try writer.write { db in
            guard var task = try ProjectTask.fetchOne(db, key: id), task.status != status else { return }
            task.status = status
            task.updatedAt = .now
            try task.update(db)
            try TaskEntry(taskID: id, kind: .status(status)).insert(db)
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

    public func append(_ entry: TaskEntry) throws {
        try writer.write { db in
            try entry.insert(db)
            if var task = try ProjectTask.fetchOne(db, key: entry.taskID) {
                task.updatedAt = .now
                try task.update(db)
            }
        }
    }

    public func entries(of id: ProjectTask.ID) throws -> [TaskEntry] {
        try writer.read { db in try Self.entries(of: id).fetchAll(db) }
    }

    /// The tasks a goal was split into, oldest first.
    public func subtasks(of id: ProjectTask.ID) throws -> [ProjectTask] {
        try writer.read { db in try ProjectTask.filter(Column("parentID") == id).order(Column("createdAt")).fetchAll(db) }
    }

    public func task(_ id: ProjectTask.ID) throws -> ProjectTask? {
        try writer.read { db in try ProjectTask.fetchOne(db, key: id) }
    }

    /// Removes the task and its history.
    public func remove(_ id: ProjectTask.ID) throws {
        _ = try writer.write { db in try ProjectTask.deleteOne(db, key: id) }
    }

    /// The project's tasks now and after every change, newest first.
    public func changes(in projectID: Project.ID) -> AsyncValueObservation<[ProjectTask]> {
        ValueObservation.tracking { db in try Self.tasks(in: projectID).fetchAll(db) }.values(in: writer)
    }

    /// A task's history now and after every change, in order.
    public func entryChanges(of id: ProjectTask.ID) -> AsyncValueObservation<[TaskEntry]> {
        ValueObservation.tracking { db in try Self.entries(of: id).fetchAll(db) }.values(in: writer)
    }

    private static func tasks(in projectID: Project.ID) -> QueryInterfaceRequest<ProjectTask> {
        ProjectTask.filter(Column("projectID") == projectID).order(Column("createdAt").desc)
    }

    private static func entries(of id: ProjectTask.ID) -> QueryInterfaceRequest<TaskEntry> {
        TaskEntry.filter(Column("taskID") == id).order(Column("at"), Column("rowid"))
    }
}
