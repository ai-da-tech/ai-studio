import Foundation
import Updates

/// The databases' own programs AI Studio fetches when the Mac hasn't got them, into its own folder: PostgreSQL's
/// and MySQL's clients as Homebrew builds them (with the libraries they need), sqlcmd, ClickHouse, mongosh and
/// MongoDB's database tools from their makers' releases — each checked against its SHA-256. Nothing is installed
/// without the user asking; the programs on the Mac's PATH and in Homebrew come first.
public enum DatabaseToolPackage: String, Sendable, CaseIterable, Identifiable {
    case postgres, mysql, sqlcmd, clickhouse, mongosh, mongoTools

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .postgres: "PostgreSQL client tools"
        case .mysql: "MySQL client tools"
        case .sqlcmd: "sqlcmd"
        case .clickhouse: "ClickHouse"
        case .mongosh: "mongosh"
        case .mongoTools: "MongoDB Database Tools"
        }
    }

    /// What it brings, for the question before downloading.
    public var programs: [String] {
        switch self {
        case .postgres: ["pg_dump", "pg_restore", "psql"]
        case .mysql: ["mysqldump", "mysql"]
        case .sqlcmd: ["sqlcmd"]
        case .clickhouse: ["clickhouse"]
        case .mongosh: ["mongosh"]
        case .mongoTools: ["mongodump", "mongorestore"]
        }
    }

    /// About how much it downloads, in megabytes.
    public var approximateMegabytes: Int {
        switch self {
        case .postgres: 45
        case .mysql: 30
        case .sqlcmd: 12
        case .clickhouse: 180
        case .mongosh: 75
        case .mongoTools: 60
        }
    }

    public static func package(for program: String) -> DatabaseToolPackage? {
        allCases.first { $0.programs.contains(program) }
    }

    /// The Homebrew formula for the clients that come as bottles.
    var formula: String? {
        switch self {
        case .postgres: "libpq"
        case .mysql: "mysql-client"
        default: nil
        }
    }

    public static let bottles = HomebrewBottles()

    var release: ReleaseTool? {
        switch self {
        case .postgres, .mysql: nil
        case .sqlcmd:
            ReleaseTool(repository: "microsoft/go-sqlcmd", command: "sqlcmd", folder: "tools/sqlcmd") { _ in "sqlcmd-darwin-arm64.tar.bz2" }
        case .clickhouse:
            ReleaseTool(repository: "ClickHouse/ClickHouse", command: "clickhouse", folder: "tools/clickhouse") { _ in "clickhouse-macos-aarch64" }
        case .mongosh:
            ReleaseTool(repository: "mongodb-js/mongosh", command: "mongosh", folder: "tools/mongosh", treeExecutable: "bin/mongosh") { tag in
                "mongosh-\(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag)-darwin-arm64.zip"
            }
        case .mongoTools:
            ReleaseTool(repository: "mongodb/mongo-tools", command: "mongodump", folder: "tools/mongo-tools", treeExecutable: "bin/mongodump",
                        feed: { try await Self.mongoToolsRelease(transport: $0) }) { _ in "" }
        }
    }

    /// The folders its programs are in once installed; empty while it isn't.
    public var installedFolders: [String] {
        if let formula {
            return Self.bottles.isInstalled(formula) ? [Self.bottles.opt(formula).appending(path: "bin").path(percentEncoded: false)] : []
        }
        guard let installed = release?.installed() else { return [] }
        return [installed.executable.deletingLastPathComponent().path(percentEncoded: false)]
    }

    public var isInstalled: Bool { !installedFolders.isEmpty }

    /// Every installed package's folders, where the command lines look after the PATH and Homebrew.
    public static var installedFolders: [String] { allCases.flatMap(\.installedFolders) }

    /// Downloads and installs it; `progress` hears what is being fetched.
    public func install(progress: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        if let formula {
            try await Self.bottles.install(formula, progress: progress)
        } else if let release {
            progress(title)
            try await release.install(try await release.latest())
        }
    }

    /// MongoDB's feed of its database tools' releases: the newest version's archive for macOS on Apple silicon.
    static func mongoToolsRelease(transport: @escaping UpdateTransport) async throws -> ReleaseTool.Release {
        let (data, response) = try await transport(URLRequest(url: URL(string: "https://downloads.mongodb.org/tools/db/release.json")!))
        guard response.statusCode == 200 else { throw UpdateError("MongoDB answered \(response.statusCode) for its tools’ releases.") }
        guard let release = mongoToolsRelease(in: try JSONSerialization.jsonObject(with: data)) else {
            throw UpdateError("MongoDB’s tools have no build for Apple silicon with its SHA-256.")
        }
        return release
    }

    static func mongoToolsRelease(in json: Any) -> ReleaseTool.Release? {
        guard let versions = (json as? [String: Any])?["versions"] as? [[String: Any]] else { return nil }
        for version in versions {
            guard let tag = version["version"] as? String else { continue }
            for download in version["downloads"] as? [[String: Any]] ?? []
                where download["name"] as? String == "macos" && download["arch"] as? String == "arm64" {
                guard let archive = download["archive"] as? [String: Any],
                      let url = (archive["url"] as? String).flatMap(URL.init(string:)),
                      let sha = (archive["sha256"] as? String)?.lowercased(), sha.count == 64 else { continue }
                return ReleaseTool.Release(tag: tag, archive: url, sha256: sha, size: 0, page: nil)
            }
        }
        return nil
    }
}

/// A package's release installed elsewhere, for tests.
enum ReleaseToolCopy {
    static func at(_ folder: URL, of tool: ReleaseTool) -> ReleaseTool {
        ReleaseTool(repository: tool.repository, command: tool.command, folder: folder, treeExecutable: tool.treeExecutable,
                    feed: tool.feed, assetName: tool.assetName)
    }
}
