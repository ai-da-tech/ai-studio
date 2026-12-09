import Foundation
import MCPKit

/// The SQL databases' own programs for dumps, as MongoDB's are run: pg_dump, pg_restore and psql; mysqldump and mysql
/// (MariaDB's mariadb-dump and mariadb where they are); sqlcmd; clickhouse client. The password never goes on a
/// command line, which anyone on the Mac can read with `ps`: it is in a file only the user can read — PostgreSQL's
/// passfile, MySQL's option file, ClickHouse's client config, read into sqlcmd's variable — deleted as the tool ends.
public enum SQLCommandLine {
    public enum Tool: String, Sendable, CaseIterable {
        case pgDump = "pg_dump", pgRestore = "pg_restore", psql
        case mysqldump, mysql, mariadbDump = "mariadb-dump", mariadb
        case sqlcmd, clickhouse
    }

    public typealias Launch = MongoCommandLine.Launch

    /// Homebrew's PostgreSQL and MySQL clients are keg-only: their programs stay in their own folders.
    static let kegs = ["libpq", "mysql-client", "postgresql@17", "postgresql@16", "mariadb"].flatMap { ["/opt/homebrew/opt/\($0)/bin", "/usr/local/opt/\($0)/bin"] }
        + ["/Applications/Postgres.app/Contents/Versions/latest/bin"]

    public static func find(_ tool: Tool, path: String = MCPConnection.toolPath,
                            isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        (path.split(separator: ":").map(String.init) + kegs + DatabaseToolPackage.installedFolders).map { "\($0)/\(tool.rawValue)" }.first(where: isExecutable)
    }

    public static func installHint(_ tool: Tool) -> String {
        switch tool {
        case .pgDump, .pgRestore, .psql: "brew install libpq"
        case .mysqldump, .mysql: "brew install mysql-client"
        case .mariadbDump, .mariadb: "brew install mariadb"
        case .sqlcmd: "brew install sqlcmd"
        case .clickhouse: "brew install --cask clickhouse"
        }
    }

    /// The programs a dump of `engine` needs, the first found of each kind; the missing one's hint otherwise.
    public static func dumper(for engine: SQLConnection.Engine, mariaDB: Bool = false) -> Result<String, Missing> {
        switch engine {
        case .postgres: return found(.pgDump)
        case .mysql: return mariaDB ? found(.mariadbDump).flatMapError { _ in found(.mysqldump) } : found(.mysqldump).flatMapError { _ in found(.mariadbDump) }
        // SQL Server and ClickHouse have no client program that writes a script: AI Studio writes it (`SQLScriptDump`).
        case .mssql, .clickhouse:
            guard let studio = scriptDumper else { return .failure(Missing(message: "\(engine.title) dumps are written by AI Studio itself.")) }
            return .success(studio)
        case .redis: return .failure(Missing(message: "Redis saves its own RDB files."))
        }
    }

    /// AI Studio's own program, which writes SQL Server's and ClickHouse's dumps as `AIStudio sql-dump`.
    public static let scriptDumper: String? = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.executablePath : nil

    public struct Missing: Error, Sendable {
        public let message: String
        /// What AI Studio can download to have it.
        public var package: DatabaseToolPackage?
    }

    static func found(_ tool: Tool) -> Result<String, Missing> {
        find(tool).map { .success($0) } ?? .failure(Missing(message: String(localized: "\(tool.rawValue) isn't installed. Install it with: \(installHint(tool))"),
                                                            package: DatabaseToolPackage.package(for: tool.rawValue)))
    }

    // MARK: Secrets

    /// The file with the password, as the tool reads it, readable by the user alone.
    public static func writeSecrets(_ connection: SQLConnection, in folder: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let text: String
        switch connection.engine {
        case .postgres:
            // hostname:port:database:username:password, with ":" and "\" escaped.
            let escape = { (value: String) in value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ":", with: "\\:") }
            text = "*:*:*:\(escape(connection.user)):\(escape(connection.password))\n"
        case .mysql:
            text = "[client]\nuser=\(optionValue(connection.user))\npassword=\(optionValue(connection.password))\n"
        case .clickhouse:
            text = "user: \(MongoCommandLine.jsonString(connection.user))\npassword: \(MongoCommandLine.jsonString(connection.password))\n"
        case .mssql, .redis:
            text = connection.password
        }
        let file = folder.appending(path: "sql-\(UUID().uuidString)" + (connection.engine == .clickhouse ? ".yaml" : connection.engine == .mysql ? ".cnf" : ""))
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// A MySQL option file's value, quoted so that spaces, `#` and quotes stay part of it.
    static func optionValue(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: Dumps

    /// A database dumped into `file`: PostgreSQL's custom format when it ends in .dump, plain SQL otherwise; MySQL's
    /// as SQL, without CREATE DATABASE, so it can be restored under another name.
    public static func dump(_ program: String, _ connection: SQLConnection, secrets: URL, database: String, to file: URL) -> Launch {
        let path = file.path(percentEncoded: false)
        switch connection.engine {
        case .postgres:
            let format = file.pathExtension.lowercased() == "dump" ? "--format=custom" : "--format=plain"
            return wrapped(program, postgresTarget(connection, database: database) + [format, "--no-owner", "--file=" + path], secrets: secrets, engine: .postgres)
        case .mssql, .clickhouse:
            // `secrets` is SQLScriptDump's connection file, with the database; it needs nothing in the environment.
            return wrapped(program, ["sql-dump", secrets.path(percentEncoded: false), path], secrets: secrets, engine: .clickhouse)
        default:
            return wrapped(program, ["--defaults-extra-file=" + secrets.path(percentEncoded: false)] + mysqlTarget(connection)
                           + ["--single-transaction", "--routines", "--triggers", "--result-file=" + path, database], secrets: secrets, engine: .mysql)
        }
    }

    /// What restoring a file into `engine` needs: pg_restore for PostgreSQL's custom and tar dumps, psql for SQL; the
    /// engine's own client for the others.
    public static func restorer(for engine: SQLConnection.Engine, file: URL, mariaDB: Bool = false) -> Result<String, Missing> {
        switch engine {
        case .postgres: return isPostgresArchive(file) ? found(.pgRestore) : found(.psql)
        case .mysql: return mariaDB ? found(.mariadb).flatMapError { _ in found(.mysql) } : found(.mysql).flatMapError { _ in found(.mariadb) }
        case .mssql: return found(.sqlcmd)
        case .clickhouse: return found(.clickhouse)
        case .redis: return .failure(Missing(message: "Redis restores its own RDB files."))
        }
    }

    /// pg_dump's custom (and directory, tar) formats begin with "PGDMP"; SQL is text.
    public static func isPostgresArchive(_ file: URL) -> Bool {
        if ["dump", "backup", "tar"].contains(file.pathExtension.lowercased()) { return true }
        guard let handle = try? FileHandle(forReadingFrom: file), let head = try? handle.read(upToCount: 5) else { return false }
        try? handle.close()
        return head == Data("PGDMP".utf8)
    }

    /// A dump restored into `database`: SQL statements run in turn, stopping at the first error, gunzipped first when
    /// the file ends in .gz; `clean` drops what a PostgreSQL archive makes before making it.
    public static func restore(_ program: String, _ connection: SQLConnection, secrets: URL, database: String, from file: URL, clean: Bool = false) -> Launch {
        let path = file.path(percentEncoded: false)
        let tool = URL(filePath: program).lastPathComponent
        switch connection.engine {
        case .postgres where tool == "pg_restore":
            return wrapped(program, postgresTarget(connection, database: database) + ["--no-owner", "--exit-on-error"] + (clean ? ["--clean", "--if-exists"] : []) + [path],
                           secrets: secrets, engine: .postgres)
        case .postgres:
            return wrapped(program, postgresTarget(connection, database: database) + ["--set=ON_ERROR_STOP=1", "--quiet"], secrets: secrets, engine: .postgres, input: file)
        case .mysql:
            return wrapped(program, ["--defaults-extra-file=" + secrets.path(percentEncoded: false)] + mysqlTarget(connection) + [database], secrets: secrets, engine: .mysql, input: file)
        case .mssql:
            var arguments = ["-S", "\(connection.host),\(connection.port ?? 1433)", "-U", connection.user, "-d", database, "-b"]
            // As the page connects: encrypted, the server's certificate trusted unless TLS is asked for.
            arguments += connection.ssl == true ? ["-N", "mandatory"] : ["-C"]
            // sqlcmd reads its script from a file; a gzipped one comes through standard input.
            if file.pathExtension.lowercased() == "gz" { return wrapped(program, arguments, secrets: secrets, engine: .mssql, input: file) }
            return wrapped(program, arguments + ["-i", path], secrets: secrets, engine: .mssql)
        case .clickhouse:
            var arguments = ["client", "--config-file=" + secrets.path(percentEncoded: false), "--host=" + connection.host, "--database=" + database, "--multiquery"]
            // The client speaks ClickHouse's native protocol, not the HTTP the page uses: 9000, or 9440 over TLS.
            arguments.append("--port=\(connection.ssl == true ? 9440 : 9000)")
            if connection.ssl == true { arguments.append("--secure") }
            return wrapped(program, arguments, secrets: secrets, engine: .clickhouse, input: file)
        case .redis:
            return Launch(executable: "/usr/bin/false", arguments: [], environment: [:])
        }
    }

    static func postgresTarget(_ connection: SQLConnection, database: String) -> [String] {
        ["--host=" + connection.host, "--port=\(connection.port ?? 5432)", "--username=" + connection.user, "--dbname=" + database, "--no-password"]
    }

    static func mysqlTarget(_ connection: SQLConnection) -> [String] {
        var arguments = ["--host=" + connection.host, "--port=\(connection.port ?? 3306)", "--protocol=TCP"]
        if connection.ssl == true { arguments.append("--ssl-mode=REQUIRED") }
        return arguments
    }

    static let secretsVariable = "AI_STUDIO_SQL_SECRETS"
    static let inputVariable = "AI_STUDIO_SQL_INPUT"

    /// Runs the tool through a shell that deletes the secrets as it ends — or is stopped — and says how it ended.
    /// PostgreSQL reads its passfile from PGPASSFILE, sqlcmd its password from SQLCMDPASSWORD; `input` goes to the
    /// tool's standard input, gunzipped when it ends in .gz.
    static func wrapped(_ executable: String, _ arguments: [String], secrets: URL, engine: SQLConnection.Engine, input: URL? = nil) -> Launch {
        var environment = [secretsVariable: secrets.path(percentEncoded: false)]
        var prepare = ""
        switch engine {
        case .postgres: environment["PGPASSFILE"] = secrets.path(percentEncoded: false)
        case .mssql:
            prepare = #"SQLCMDPASSWORD="$(cat "$\#(secretsVariable)")"; export SQLCMDPASSWORD; "#
            // SQL Server's own self-signed certificates have negative serial numbers, which Go refuses by default.
            environment["GODEBUG"] = "x509negativeserial=1"
        default: break
        }
        var run = #""$@""#
        if let input {
            environment[inputVariable] = input.path(percentEncoded: false)
            run = input.pathExtension.lowercased() == "gz" ? #"gunzip -c "$\#(inputVariable)" | "$@""# : #""$@" < "$\#(inputVariable)""#
        }
        let script = #"trap 'rm -f "$\#(secretsVariable)"' EXIT HUP INT TERM; \#(prepare)\#(run); status=$?; echo; if [ $status -eq 0 ]; then echo "[done]"; else echo "[failed: exit $status]"; fi; exit $status"#
        return Launch(executable: "/bin/sh", arguments: ["-c", script, "sh", executable] + arguments, environment: environment)
    }
}
