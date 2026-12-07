import AppKit
import Databases
import Environments
import StudioArt
import SwiftUI
import Terminals
import UniformTypeIdentifiers

/// MongoDB's own programs for a connection, as the mongo-compass extension has them: mongosh as a console, a
/// database or a collection dumped with mongodump and restored with mongorestore, documents imported from a file.
extension MongoBrowser {
    /// Opens mongosh, in `database` when given; the console open before closes.
    func openShell(database: String?) {
        if let shell, shellDatabase == database, shell.isRunning { return }
        guard let mongosh = MongoCommandLine.find(.mongosh) else {
            message = missing(.mongosh)
            return
        }
        shell?.close()
        let launch = MongoCommandLine.shell(mongosh, uri: connection.uri, database: database)
        shell = TerminalSession(name: database.map { "mongosh · \($0)" } ?? "mongosh",
                                launch: ProcessLaunch(executable: launch.executable, arguments: launch.arguments, environment: launch.environment))
        shellDatabase = database
    }

    /// mongodump of a database, or one of its collections, into a gzipped archive the user names.
    func dump(_ database: String, collection: String? = nil) {
        guard let mongodump = MongoCommandLine.find(.mongodump) else {
            message = missing(.mongodump)
            return
        }
        let panel = NSSavePanel()
        panel.title = String(localized: "Dump \(collection.map { "\(database).\($0)" } ?? database)")
        panel.nameFieldStringValue = "\([database, collection].compactMap { $0 }.joined(separator: "."))-\(Date.now.formatted(.iso8601.year().month().day())).archive.gz"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(String(localized: "mongodump \(database)")) { config in
            MongoCommandLine.dump(mongodump, config: config, database: database, collection: collection, to: url)
        }
    }

    /// mongorestore of an archive or a dump folder into `database`, after asking which database the dump holds and
    /// whether collections there are dropped first.
    func restore(into database: String) {
        guard let mongorestore = MongoCommandLine.find(.mongorestore) else {
            message = missing(.mongorestore)
            return
        }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Restore into \(database)")
        panel.message = String(localized: "A mongodump archive (.archive, .gz) or a dump folder")
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true

        let alert = NSAlert()
        alert.messageText = String(localized: "Restore \(url.lastPathComponent) into \(database)?")
        alert.informativeText = String(localized: "Documents are added to \(connection.name). Name the database the dump was taken from; its collections go into \(database).")
        let source = NSTextField(string: database)
        source.placeholderString = String(localized: "Database in the dump")
        source.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = source
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Drop each collection before restoring it")
        alert.suppressionButton?.state = .off
        alert.addButton(withTitle: String(localized: "Restore"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let from = source.stringValue.trimmingCharacters(in: .whitespaces)
        let drop = alert.suppressionButton?.state == .on
        run(String(localized: "mongorestore \(database)")) { config in
            MongoCommandLine.restore(mongorestore, config: config, from: url, isFolder: isFolder,
                                     database: from.isEmpty ? nil : from, as: database, drop: drop)
        }
    }

    /// Inserts the documents of a JSON or JSON Lines file into a collection.
    func importDocuments(into database: String, _ collection: String) {
        guard let session else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import into \(database).\(collection)")
        panel.message = String(localized: "JSON: an array of documents, or one document a line (Extended JSON or as mongosh writes them)")
        panel.allowedContentTypes = [.json, .plainText, UTType(filenameExtension: "jsonl") ?? .json, UTType(filenameExtension: "ndjson") ?? .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let count = try await session.importDocuments(database, collection, from: url)
                message = String(localized: "Imported \(count) documents into \(database).\(collection).")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func run(_ title: String, _ launch: (URL) -> MongoCommandLine.Launch) {
        do {
            let config = try MongoCommandLine.writeConfig(uri: connection.uri)
            let made = launch(config)
            job?.close()
            job = TerminalSession(name: title, launch: ProcessLaunch(executable: made.executable, arguments: made.arguments, environment: made.environment))
        } catch {
            message = error.localizedDescription
        }
    }

    private func missing(_ tool: MongoCommandLine.Tool) -> String {
        String(localized: "\(tool.rawValue) isn't installed. Install it with: \(MongoCommandLine.installHint(tool))")
    }
}

/// The connection's mongosh, in the page: a terminal, and which database it was opened in.
struct MongoShellPage: View {
    let browser: MongoBrowser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(.secondary)
                Text(verbatim: browser.shell?.name ?? "mongosh").font(.headline)
                if browser.connection.readOnly {
                    Text("Read only server")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .help("The MCP server is set read-only; mongosh connects with the same user, which may still write")
                }
                Spacer()
                Menu {
                    Button("Without a Database") { browser.openShell(database: nil) }
                    Divider()
                    ForEach(browser.databases, id: \.name) { database in
                        Button(database.name) { browser.openShell(database: database.name) }
                    }
                } label: {
                    Label("Database", systemImage: "cylinder")
                }
                .fixedSize()
                Button {
                    let database = browser.shellDatabase
                    browser.shell?.close()
                    browser.shell = nil
                    browser.openShell(database: database)
                } label: {
                    Label("Restart", systemImage: "arrow.clockwise")
                }
                .help("Start mongosh again")
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let shell = browser.shell {
                TerminalPane(session: shell)
                    .id(shell.id)
            } else if MongoCommandLine.find(.mongosh) == nil {
                ContentUnavailableView {
                    Label("mongosh Isn't Installed", systemImage: "terminal")
                } description: {
                    Text(verbatim: MongoCommandLine.installHint(.mongosh))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if browser.shell == nil { browser.openShell(database: nil) }
        }
    }
}

/// A dump or a restore as it runs: the tool's own output, and Close, which stops it if it still runs.
struct MongoJobSheet: View {
    let session: TerminalSession
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            TerminalPane(session: session).frame(minWidth: 760, minHeight: 420)
            HStack {
                Text(verbatim: session.name).font(.callout).foregroundStyle(.secondary)
                if session.isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Button(session.isRunning ? "Stop" : "Close") {
                    session.close()
                    close()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
    }
}
