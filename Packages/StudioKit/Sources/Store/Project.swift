import Foundation
import GRDB

/// A folder or repository AI Studio works on: where its code comes from, where its files live and its
/// commands run, which agents work on it and which MCP servers they may use.
/// Tasks and memory hang off a project as their stages arrive (docs/ROADMAP.md).
public struct Project: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var source: ProjectSource
    public var environment: ProjectEnvironment
    /// Handles of the agents working on the project, without `@`.
    public var agentIDs: [String]
    /// Names of the MCP servers its agents may use, as their configs name them.
    public var mcpServers: [String]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        source: ProjectSource,
        environment: ProjectEnvironment,
        agentIDs: [String] = ["default"],
        mcpServers: [String] = [],
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.environment = environment
        self.agentIDs = agentIDs
        self.mcpServers = mcpServers
        self.createdAt = createdAt
    }
}

/// Where a project's code comes from.
public enum ProjectSource: Hashable, Sendable, Codable {
    /// A folder on this Mac.
    case folder(path: String)
    /// A git repository, cloned into the project's environment.
    case repository(url: String)
}

/// Where a project's files live and its commands run; one per project.
/// SSH and the sandbox are kept from the start; commands run through them from stage 3.5.
public enum ProjectEnvironment: Hashable, Sendable, Codable {
    /// A folder on this Mac.
    case local(path: String)
    /// A folder on a remote machine, reached by a host from `~/.ssh/config`.
    case ssh(host: String, path: String)
    /// A Docker container with a private clone of the source. An empty image is detected from the project.
    case sandbox(image: String)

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

    /// Source, environment and lists are stored as JSON, so new kinds need no migration.
    public static func databaseJSONEncoder(for column: String) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}
