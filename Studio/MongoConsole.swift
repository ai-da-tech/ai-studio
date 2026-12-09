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
    /// Opens the query page in `database`, when given; the script stays as it was.
    func openQuery(database: String?) {
        if let database { scriptDatabase = database }
    }

    /// Runs the script with mongosh; what it gives replaces what the last run gave.
    func runScript() {
        guard let mongosh = MongoCommandLine.find(.mongosh) else {
            offer(.mongosh) { [weak self] in self?.runScript() }
            return
        }
        scriptRun?.cancel()
        let uri = connection.uri, database = scriptDatabase, script = script
        scriptRun = Task {
            let outcome = await MongoScript.run(mongosh, uri: uri, database: database, script: script)
            guard !Task.isCancelled else { return }
            scriptOutcome = outcome
            scriptRun = nil
        }
    }

    func stopScript() {
        scriptRun?.cancel()
        scriptRun = nil
    }

    /// mongodump of a database, or one of its collections, into a gzipped archive the user names.
    func dump(_ database: String, collection: String? = nil) {
        guard let mongodump = MongoCommandLine.find(.mongodump) else {
            offer(.mongodump) { [weak self] in self?.dump(database, collection: collection) }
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
            offer(.mongorestore) { [weak self] in self?.restore(into: database) }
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

    /// mongorestore of a whole dump into the server: every database in it under its own name, or one of them under
    /// the name asked (a new database is made as it is restored into).
    func restoreDump() {
        guard let mongorestore = MongoCommandLine.find(.mongorestore) else {
            offer(.mongorestore) { [weak self] in self?.restoreDump() }
            return
        }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Restore a Dump into \(connection.name)")
        panel.message = String(localized: "A mongodump archive (.archive, .gz) or a dump folder")
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true

        let alert = NSAlert()
        alert.messageText = String(localized: "Restore \(url.lastPathComponent) into \(connection.name)?")
        alert.informativeText = String(localized: "Every database of the dump is restored under its own name. To restore one of them only, name it; to put it under another name, give that too — a database that doesn't exist is made.")
        let source = NSTextField(string: "")
        source.placeholderString = String(localized: "Database in the dump (all when empty)")
        let target = NSTextField(string: "")
        target.placeholderString = String(localized: "Restore as (the same name when empty)")
        let stack = NSStackView(views: [source, target])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        for field in [source, target] { field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        alert.accessoryView = stack
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Drop each collection before restoring it")
        alert.suppressionButton?.state = .off
        alert.addButton(withTitle: String(localized: "Restore"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let from = source.stringValue.trimmingCharacters(in: .whitespaces)
        let to = target.stringValue.trimmingCharacters(in: .whitespaces)
        let drop = alert.suppressionButton?.state == .on
        run(String(localized: "mongorestore \(url.lastPathComponent)")) { config in
            MongoCommandLine.restore(mongorestore, config: config, from: url, isFolder: isFolder,
                                     database: from.isEmpty ? nil : from, as: from.isEmpty || to.isEmpty ? nil : to, drop: drop)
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

    /// Offers to download the missing program, and goes on once it's there.
    private func offer(_ tool: MongoCommandLine.Tool, then: @escaping @MainActor () -> Void) {
        if let package = DatabaseToolPackage.package(for: tool.rawValue) {
            DatabaseToolDownloads.shared.offer(package, for: tool.rawValue, then: then)
        } else {
            message = missing(tool)
        }
    }

    private func missing(_ tool: MongoCommandLine.Tool) -> String {
        String(localized: "\(tool.rawValue) isn't installed. Install it with: \(MongoCommandLine.installHint(tool))")
    }
}

/// A mongosh script run as a SQL query is: written, run with ⌘↩, its documents shown as the collection's are —
/// no shell to type into.
struct MongoQueryPage: View {
    @Bindable var browser: MongoBrowser
    @State private var asksToRun = false
    @AppStorage("MongoQueryLook") private var look = MongoCollectionState.Look.list

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    Button("No Database") { browser.scriptDatabase = nil }
                    Divider()
                    ForEach(browser.databases, id: \.name) { database in
                        Button(database.name) { browser.scriptDatabase = database.name }
                    }
                } label: {
                    Label(browser.scriptDatabase ?? String(localized: "No Database"), systemImage: "cylinder")
                }
                .fixedSize()
                .help("The database `db` is in")
                if browser.connection.readOnly {
                    Text("Read only server")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .help("The MCP server is set read-only; mongosh connects with the same user, which may still write")
                }
                Spacer()
                if browser.scriptRun != nil {
                    ProgressView().controlSize(.small)
                    Button("Stop") { browser.stopScript() }
                } else {
                    Button {
                        if MongoScript.mayWrite(browser.script) { asksToRun = true } else { browser.runScript() }
                    } label: {
                        Label("Run", systemImage: "play.fill")
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(browser.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Run the script (⌘↩); a cursor's first \(MongoScript.documentLimit) documents are shown")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            VSplitView {
                TextEditor(text: $browser.script)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .autocorrectionDisabled()
                    .padding(6)
                    .frame(minHeight: 80, idealHeight: 160)
                    .accessibilityLabel("Query")
                    .overlay(alignment: .topLeading) {
                        if browser.script.isEmpty {
                            Text(verbatim: "db.orders.find({ status: \"new\" }).sort({ createdAt: -1 }).limit(20)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .allowsHitTesting(false)
                        }
                    }
                result
                    .frame(minHeight: 120, maxHeight: .infinity)
            }
        }
        .confirmationDialog("Run a script that may change the database?", isPresented: $asksToRun) {
            Button("Run on “\(browser.name)”", role: .destructive) { browser.runScript() }
        } message: {
            Text("It writes, drops or runs a command. It runs as the connection's user, with no undo.")
        }
    }

    @ViewBuilder private var result: some View {
        switch browser.scriptOutcome {
        case nil:
            if MongoCommandLine.find(.mongosh) == nil {
                ContentUnavailableView {
                    Label("mongosh Isn't Installed", systemImage: "terminal")
                } description: {
                    Text("AI Studio can download it into its own folder, or install it with: \(MongoCommandLine.installHint(.mongosh))")
                        .textSelection(.enabled)
                } actions: {
                    if DatabaseToolDownloads.shared.running[.mongosh] != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Download mongosh") { DatabaseToolDownloads.shared.install(.mongosh) }
                    }
                }
            } else {
                Text("Write a query and press ⌘↩.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .documents(let documents)?:
            VStack(spacing: 0) {
                HStack {
                    Text("\(documents.count) documents")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Look", selection: $look) {
                        Image(systemName: "list.bullet").tag(MongoCollectionState.Look.list)
                        Image(systemName: "curlybraces").tag(MongoCollectionState.Look.json)
                        Image(systemName: "tablecells").tag(MongoCollectionState.Look.table)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                MongoDocumentsResult(documents: documents, start: 0, look: look, actions: nil)
            }
        case .value(let text)?:
            ScrollView {
                Text(verbatim: text)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        case .done?:
            Text("Done.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message)?:
            ScrollView {
                Text(verbatim: message)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(StudioColor.failure)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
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
