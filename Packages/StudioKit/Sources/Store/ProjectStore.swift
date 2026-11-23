import Foundation
import GRDB

/// Adds, lists and removes projects. Removing a project forgets it; its files stay where they are.
public struct ProjectStore: Sendable {
    let writer: any DatabaseWriter

    /// All projects, by name.
    public func all() throws -> [Project] {
        try writer.read { db in try Self.byName.fetchAll(db) }
    }

    /// Adds `project`. A project with the same repositories in the same environment returns that project unchanged.
    @discardableResult
    public func add(_ project: Project) throws -> Project {
        try writer.write { db in
            let key = project.repositories.map { [$0.path, "\($0.source)"] }
            if let existing = try Project.fetchAll(db).first(where: { $0.environment == project.environment && $0.repositories.map { [$0.path, "\($0.source)"] } == key }) {
                return existing
            }
            // Returned as stored, so it equals what a later read gives (SQLite keeps milliseconds).
            return try project.insertAndFetch(db)
        }
    }

    /// Adds `folder` on this Mac as a project named after it, worked on in place.
    @discardableResult
    public func addLocal(folder: URL) throws -> Project {
        let path = Self.path(of: folder)
        let repository = ProjectRepository(name: folder.lastPathComponent, source: .folder(path: path), path: path)
        return try add(Project(name: folder.lastPathComponent, repositories: [repository], environment: .local))
    }

    /// A folder's path as projects store it: standardized, without a trailing slash.
    public static func path(of folder: URL) -> String {
        folder.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
    }

    /// Saves an edited project: name, repositories, environment, agents and MCP servers.
    public func update(_ project: Project) throws {
        try writer.write { db in
            guard var stored = try Project.fetchOne(db, key: project.id) else { return }
            let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { stored.name = name }
            stored.repositories = project.repositories
            stored.environment = project.environment
            stored.agentIDs = project.agentIDs
            stored.mcpServers = project.mcpServers
            try stored.update(db)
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
