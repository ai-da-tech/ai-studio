import Foundation
import GRDB
import Secrets
import Synchronization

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
            let vault = bufferedVault(db)
            var project = project
            project.mcpServers = try project.mcpServers.map { try MCPSecrets.store($0, of: project.id, in: vault) }
            // Returned as stored, so it equals what a later read gives (SQLite keeps milliseconds).
            return try project.insertAndFetch(db)
        }
    }

    /// Adds `folder` on this Mac as a project named after it, worked on in place: the folder itself, or the git
    /// repositories inside it when it holds several and isn't one. A project on this Mac that has the folder as one
    /// of its repositories already — edited since, or a workspace of several — is returned instead.
    @discardableResult
    public func addLocal(folder: URL) throws -> Project {
        let path = Self.path(of: folder)
        if let existing = try all().first(where: { $0.environment == .local && $0.repositories.contains { $0.path == path } }) {
            return existing
        }
        return try add(Project(name: folder.lastPathComponent, repositories: Self.repositories(in: folder), environment: .local))
    }

    /// What adding `folder` adds: the folder when it is a git working copy or holds none; otherwise each one
    /// found inside it, four folders down at most, in path order — a workspace of several repositories.
    public static func repositories(in folder: URL) -> [ProjectRepository] {
        let found = gitFolders(in: folder)
        let folders = found.isEmpty ? [folder] : found
        return folders.map { folder in
            let path = path(of: folder)
            return ProjectRepository(name: folder.lastPathComponent, source: .folder(path: path), path: path)
        }
    }

    /// Folders that build tools and package managers fill, never a repository of the user's.
    static let skippedFolders: Set<String> = ["node_modules", "Pods", "vendor", "build", "dist", "target", "DerivedData", ".build"]

    static func gitFolders(in folder: URL, depth: Int = 4) -> [URL] {
        let files = FileManager.default
        if files.fileExists(atPath: folder.appending(path: ".git").path(percentEncoded: false)) { return [folder] }
        guard depth > 0, let children = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                         options: [.skipsHiddenFiles]) else { return [] }
        return children
            .filter { child in
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true && !skippedFolders.contains(child.lastPathComponent)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .flatMap { gitFolders(in: $0, depth: depth - 1) }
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
            stored.engines = project.engines
            stored.rules = project.rules
            stored.roleSkills = project.roleSkills
            stored.packs = project.packs
            stored.worktrees = project.worktrees
            stored.peopleTeams = project.peopleTeams
            let vault = bufferedVault(db)
            let servers = try project.mcpServers.map { try MCPSecrets.store($0, of: project.id, in: vault) }
            let old = stored.mcpServers
            db.afterNextTransaction(onCommit: { _ in forget(secretsOf: old, keptBy: servers) })
            stored.mcpServers = servers
            try stored.update(db)
        }
    }

    /// Moves secrets that projects still hold in the database into the vault — those saved before secrets
    /// went to the keychain. Returns how many projects changed.
    @discardableResult
    public func moveSecretsToVault() throws -> Int {
        try writer.write { db in
            let vault = bufferedVault(db)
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

    private func bufferedVault(_ db: Database) -> any SecretVault {
        let changes = ProjectSecretChanges(base: vault)
        db.afterNextTransaction(onCommit: { _ in }, onRollback: { _ in changes.restore() })
        return changes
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
            if let project = try Project.fetchOne(db, key: id) {
                db.afterNextTransaction(onCommit: { _ in forget(secretsOf: project.mcpServers, keptBy: []) })
            }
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

/// Keep undo information only for the lifetime of the existing database write.
private final class ProjectSecretChanges: SecretVault {
    let base: any SecretVault
    private let previous = Mutex<[(String, String?)]>([])

    init(base: any SecretVault) { self.base = base }

    func read(_ account: String) throws -> String? { try base.read(account) }

    func save(_ value: String, as account: String) throws {
        let old = try read(account)
        guard old != value else { return }
        try base.save(value, as: account)
        previous.withLock { $0.append((account, old)) }
    }

    func delete(_ account: String) throws {
        let old = try read(account)
        try base.delete(account)
        previous.withLock { $0.append((account, old)) }
    }

    func restore() {
        for (account, value) in previous.withLock({ $0 }).reversed() {
            if let value { try? base.save(value, as: account) }
            else { try? base.delete(account) }
        }
    }
}
