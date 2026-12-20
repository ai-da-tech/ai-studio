import Foundation
import GRDB

public enum DependencyFailure: Error, Equatable {
    case differentProject, cycle
}

extension TaskStore {
    public struct Dependency: Sendable, Hashable {
        public let task: UUID
        public let prerequisite: UUID
    }

    public func dependencies(of id: UUID) throws -> [Dependency] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT taskID, prerequisite FROM taskDependency WHERE taskID = ? OR prerequisite = ?
                """, arguments: [id, id]).map { Dependency(task: $0["taskID"], prerequisite: $0["prerequisite"]) }
        }
    }

    public func link(_ id: UUID, after prerequisite: UUID) throws {
        try writer.write { db in
            guard let task = try ProjectTask.fetchOne(db, key: id),
                  let other = try ProjectTask.fetchOne(db, key: prerequisite),
                  task.projectID == other.projectID else { throw DependencyFailure.differentProject }
            let cycle = try Bool.fetchOne(db, sql: """
                WITH RECURSIVE ancestors(id) AS (
                    SELECT ? UNION SELECT d.prerequisite FROM taskDependency d JOIN ancestors a ON d.taskID = a.id
                )
                SELECT EXISTS(SELECT 1 FROM ancestors WHERE id = ?)
                """, arguments: [prerequisite, id])
            guard cycle == false else { throw DependencyFailure.cycle }
            try db.execute(sql: "INSERT OR IGNORE INTO taskDependency(taskID, prerequisite) VALUES (?, ?)", arguments: [id, prerequisite])
        }
    }

    public func unlink(_ link: Dependency) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM taskDependency WHERE taskID = ? AND prerequisite = ?",
                           arguments: [link.task, link.prerequisite])
        }
    }
}
