import Foundation
import GRDB

/// A folder or repository AI Studio works on, and where its files live and its commands run.
/// Tasks, agents and memory hang off a project as their stages arrive (docs/ROADMAP.md).
public struct Project: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var environment: ProjectEnvironment
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, environment: ProjectEnvironment, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.environment = environment
        self.createdAt = createdAt
    }
}

/// Where a project's files live and its commands run; one per project.
/// SSH and the Docker sandbox arrive with stage 3.5.
public enum ProjectEnvironment: Hashable, Sendable, Codable {
    /// A folder on this Mac.
    case local(path: String)

    /// The folder, as a path in the environment.
    public var path: String {
        switch self {
        case .local(let path): path
        }
    }
}

extension Project: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "project"

    /// The environment is stored as JSON, so new kinds need no migration.
    public static func databaseJSONEncoder(for column: String) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}
