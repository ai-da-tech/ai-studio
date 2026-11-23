import Foundation
import GRDB

/// Adds, lists and removes projects. Removing a project forgets it; its files stay where they are.
public struct ProjectStore: Sendable {
    let writer: any DatabaseWriter

    /// All projects, by name.
    public func all() throws -> [Project] {
        try writer.read { db in try Self.byName.fetchAll(db) }
    }

    /// Adds `folder` on this Mac as a project named after it. A folder that is already a project
    /// returns that project unchanged.
    @discardableResult
    public func addLocal(folder: URL) throws -> Project {
        let path = folder.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
        return try writer.write { db in
            if let existing = try Project.fetchAll(db).first(where: { $0.environment == .local(path: path) }) {
                return existing
            }
            // Returned as stored, so it equals what a later read gives (SQLite keeps milliseconds).
            return try Project(name: folder.lastPathComponent, environment: .local(path: path)).insertAndFetch(db)
        }
    }

    public func rename(_ id: Project.ID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try writer.write { db in
            guard var project = try Project.fetchOne(db, key: id) else { return }
            project.name = trimmed
            try project.update(db)
        }
    }

    public func remove(_ id: Project.ID) throws {
        _ = try writer.write { db in try Project.deleteOne(db, key: id) }
    }

    /// The projects now and after every change, by name.
    public func changes() -> AsyncValueObservation<[Project]> {
        ValueObservation.tracking { db in try Self.byName.fetchAll(db) }.values(in: writer)
    }

    private static var byName: QueryInterfaceRequest<Project> {
        Project.order(Column("name").collating(.localizedCaseInsensitiveCompare))
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > 1 && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
