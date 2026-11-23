import Foundation
import GRDB

/// What AI Studio works on: one or more repositories, the environment where their files live and commands run,
/// which agents work on it and which MCP servers they may use. Tasks hang off a project (docs/ROADMAP.md).
public struct Project: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    /// The repositories the project spans, the first one being its main one.
    public var repositories: [ProjectRepository]
    public var environment: ProjectEnvironment
    /// Handles of the agents working on the project, without `@`.
    public var agentIDs: [String]
    /// The MCP servers its agents may use.
    public var mcpServers: [MCPServerConfig]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        repositories: [ProjectRepository],
        environment: ProjectEnvironment,
        agentIDs: [String] = ["default"],
        mcpServers: [MCPServerConfig] = [],
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.repositories = repositories
        self.environment = environment
        self.agentIDs = agentIDs
        self.mcpServers = mcpServers
        self.createdAt = createdAt
    }

    /// The folders of a project on this Mac, one per repository; empty for SSH and sandbox projects,
    /// whose files are elsewhere.
    public var localFolders: [URL] {
        guard environment == .local else { return [] }
        return repositories.compactMap { $0.path.isEmpty ? nil : URL(filePath: $0.path, directoryHint: .isDirectory) }
    }
}

/// One repository of a project: where its code comes from, and where its working copy is in the project's
/// environment — a folder on this Mac, on the SSH host, or the folder a sandbox is made from.
public struct ProjectRepository: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var source: ProjectSource
    /// The working copy's path in the environment; empty until it is checked out there.
    public var path: String

    public init(id: UUID = UUID(), name: String, source: ProjectSource, path: String) {
        self.id = id
        self.name = name
        self.source = source
        self.path = path
    }
}

/// Where a repository's code comes from.
public enum ProjectSource: Hashable, Sendable, Codable {
    /// A folder on this Mac.
    case folder(path: String)
    /// A git repository, cloned into the project's environment.
    case repository(url: String)
}

/// Where a project's files live and its commands run; one per project, shared by its repositories.
/// SSH commands run through it from stage 3.5.
public enum ProjectEnvironment: Hashable, Sendable, Codable {
    /// This Mac.
    case local
    /// A remote machine, reached by a host from `~/.ssh/config`.
    case ssh(host: String)
    /// A Docker Sandbox (`sbx`): a microVM with private clones of the repositories, built from an sbx kit
    /// (`shell` when empty).
    case sandbox(kit: String)

    public enum Kind: String, CaseIterable, Sendable {
        case local, ssh, sandbox
    }

    public var kind: Kind {
        switch self {
        case .local: .local
        case .ssh: .ssh
        case .sandbox: .sandbox
        }
    }
}

extension Project: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "project"

    /// Repositories, environment and lists are stored as JSON, so new kinds need no migration.
    public static func databaseJSONEncoder(for column: String) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}
