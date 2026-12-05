import Foundation
import GRDB
import Secrets

/// Adds, lists and removes projects. Removing a project forgets it; its files stay where they are.
/// MCP servers' secrets are kept in the vault, not the database (see `MCPSecrets`).
public struct ProjectStore: Sendable {
    let writer: any DatabaseWriter
    let vault: any SecretVault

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
            var project = project
            project.mcpServers = try project.mcpServers.map { try MCPSecrets.store($0, of: project.id, in: vault) }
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

    /// Saves an edited project: name, repositories, environment, agents, MCP servers, task sources and hooks.
    public func update(_ project: Project) throws {
        try writer.write { db in
            guard var stored = try Project.fetchOne(db, key: project.id) else { return }
            let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { stored.name = name }
            stored.repositories = project.repositories
            stored.environment = project.environment
            stored.agentIDs = project.agentIDs
            stored.taskSources = project.taskSources
            stored.team = project.team
            stored.hooks = project.hooks
            let servers = try project.mcpServers.map { try MCPSecrets.store($0, of: project.id, in: vault) }
            forget(secretsOf: stored.mcpServers, keptBy: servers)
            stored.mcpServers = servers
            try stored.update(db)
        }
    }

    /// Moves secrets that projects still hold in the database into the vault — those saved before secrets
    /// went to the keychain. Returns how many projects changed.
    @discardableResult
    public func moveSecretsToVault() throws -> Int {
        try writer.write { db in
            var moved = 0
            for var project in try Project.fetchAll(db) {
                let servers = try project.mcpServers.map { try MCPSecrets.store($0, of: project.id, in: vault) }
                guard servers != project.mcpServers else { continue }
                project.mcpServers = servers
                try project.update(db)
                moved += 1
            }
            return moved
        }
    }

    /// Saves servers as they are, secrets and all, as projects were saved before the vault: for tests of the move.
    package func updateWithoutVault(_ project: Project, servers: [MCPServerConfig]) throws {
        try writer.write { db in
            var project = project
            project.mcpServers = servers
            try project.update(db)
        }
    }

    /// Deletes the vault's secrets the old servers referred to and the new ones don't.
    private func forget(secretsOf old: [MCPServerConfig], keptBy new: [MCPServerConfig]) {
        let kept = new.reduce(into: Set<String>()) { $0.formUnion(MCPSecrets.accounts(of: $1)) }
        for account in old.reduce(into: Set<String>(), { $0.formUnion(MCPSecrets.accounts(of: $1)) }).subtracting(kept) {
            try? vault.delete(account)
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

    /// Forgets the project and deletes its secrets from the vault.
    public func remove(_ id: Project.ID) throws {
        try writer.write { db in
            if let project = try Project.fetchOne(db, key: id) { forget(secretsOf: project.mcpServers, keptBy: []) }
            _ = try Project.deleteOne(db, key: id)
        }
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
