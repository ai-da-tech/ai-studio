import AppKit
import Databases
import Environments
import Terminals

/// A SQL database dumped to a file and a dump restored into it, with the engine's own programs (pg_dump, psql and
/// pg_restore; mysqldump and mysql; sqlcmd; clickhouse client) run in a sheet that shows their output.
extension SQLBrowser {
    var isMariaDB: Bool {
        if case .connected(let version) = state { return version.localizedCaseInsensitiveContains("mariadb") }
        return false
    }

    /// PostgreSQL and MySQL have a dump program; SQL Server and ClickHouse back up on the server itself.
    var canDump: Bool { [.postgres, .mysql].contains(entry.connection.engine) && session != nil }

    /// The connection's database dumped into a file the user names: PostgreSQL's custom format (or SQL when the
    /// name ends in .sql), MySQL's SQL.
    func dump() {
        let connection = entry.connection
        let program: String
        switch SQLCommandLine.dumper(for: connection.engine, mariaDB: isMariaDB) {
        case .success(let found): program = found
        case .failure(let missing):
            if let package = missing.package {
                DatabaseToolDownloads.shared.offer(package, for: package.programs[0]) { [weak self] in self?.dump() }
            } else {
                message = missing.message
            }
            return
        }
        guard let database = askDatabase(String(localized: "Dump which database of \(name)?"), default: connection.database) else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Dump \(database)")
        let day = Date.now.formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "\(database)-\(day).\(connection.engine == .postgres ? "dump" : "sql")"
        panel.message = connection.engine == .postgres ? String(localized: "A name ending in .dump makes pg_dump's custom format, for pg_restore; .sql makes SQL.") : ""
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(String(localized: "Dump \(database)")) { secrets in
            SQLCommandLine.dump(program, connection, secrets: secrets, database: database, to: url)
        }
    }

    /// A dump the user picks — SQL, gzipped SQL, or a pg_dump archive — restored into a database they name.
    func restoreDump() {
        let connection = entry.connection
        let panel = NSOpenPanel()
        panel.title = String(localized: "Restore a Dump into \(name)")
        panel.message = switch connection.engine {
        case .postgres: String(localized: "A SQL file (.sql, .sql.gz) or a pg_dump archive (.dump, .tar)")
        default: String(localized: "A SQL file (.sql, .sql.gz)")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        restore(url)
    }

    /// The picked dump restored, once its program is here.
    private func restore(_ url: URL) {
        let connection = entry.connection
        let program: String
        switch SQLCommandLine.restorer(for: connection.engine, file: url, mariaDB: isMariaDB) {
        case .success(let found): program = found
        case .failure(let missing):
            if let package = missing.package {
                DatabaseToolDownloads.shared.offer(package, for: package.programs[0]) { [weak self] in self?.restore(url) }
            } else {
                message = missing.message
            }
            return
        }
        let archive = connection.engine == .postgres && SQLCommandLine.isPostgresArchive(url)

        let alert = NSAlert()
        alert.messageText = String(localized: "Restore \(url.lastPathComponent) into \(name)?")
        alert.informativeText = String(localized: "Its statements run in the database named here, as the connection's user, stopping at the first error. The database must exist.")
        let field = NSTextField(string: connection.database)
        field.placeholderString = String(localized: "Database")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        if archive {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Drop what the dump makes before making it")
            alert.suppressionButton?.state = .off
        }
        alert.addButton(withTitle: String(localized: "Restore"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let database = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { return }
        let clean = archive && alert.suppressionButton?.state == .on
        run(String(localized: "Restore into \(database)")) { secrets in
            SQLCommandLine.restore(program, connection, secrets: secrets, database: database, from: url, clean: clean)
        }
    }

    private func askDatabase(_ title: String, default database: String) -> String? {
        guard database.isEmpty else { return database }
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: "")
        field.placeholderString = String(localized: "Database")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Continue"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private func run(_ title: String, _ launch: (URL) -> SQLCommandLine.Launch) {
        do {
            let secrets = try SQLCommandLine.writeSecrets(entry.connection)
            let made = launch(secrets)
            job?.close()
            job = TerminalSession(name: title, launch: ProcessLaunch(executable: made.executable, arguments: made.arguments, environment: made.environment))
        } catch {
            message = error.localizedDescription
        }
    }
}
