import Foundation
import GRDB

/// AI Studio's SQLite database: opened once per launch, migrated on open.
public final class StudioDatabase: Sendable {
    let writer: any DatabaseWriter

    /// Opens (or creates) the database at `url`, creating its folder.
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try DatabasePool(path: url.path)
        try Self.migrator.migrate(writer)
    }

    /// A database that lives only in memory, for tests and previews.
    public init() throws {
        writer = try DatabaseQueue()
        try Self.migrator.migrate(writer)
    }

    /// `~/Library/Application Support/AI Studio/studio.sqlite`.
    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio", directoryHint: .isDirectory).appending(path: "studio.sqlite")
    }

    public var projects: ProjectStore { ProjectStore(writer: writer) }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: projects") { db in
            try db.create(table: Project.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("name", .text).notNull()
                table.column("environment", .jsonText).notNull()
                table.column("createdAt", .datetime).notNull()
            }
        }
        return migrator
    }
}
