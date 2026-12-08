import AppKit
import Databases
import MCPKit
import Observation
import StudioArt
import SwiftUI
import Terminals

/// One SQL database of the project — PostgreSQL, MySQL, SQL Server or ClickHouse — through the helper with
/// their own drivers: its schemas and tables, each table's state, and the console.
@MainActor
@Observable
final class SQLBrowser {
    enum State { case connecting, connected(String), failed(String) }

    let entry: ProjectMCP.HelperConnection
    private(set) var state = State.connecting
    private(set) var schemas: [SQLSession.Schema] = []
    private(set) var session: SQLSession?
    /// Schemas open in the sidebar; the first one at the start.
    var expanded: Set<String> = []
    let console = SQLConsoleState()
    /// The Overview page's numbers and charts, kept while the user goes elsewhere.
    let server = DatabaseOverviewState()
    /// A dump or restore running in its sheet, and what to tell the user when one can't start.
    var job: TerminalSession?
    var message: String?
    private var tables: [String: SQLTableState] = [:]

    init(_ entry: ProjectMCP.HelperConnection) {
        self.entry = entry
    }

    var name: String { entry.name }

    func connect() async {
        state = .connecting
        do {
            let session = SQLSession()
            self.session = session
            let version = try await session.connect(entry.connection)
            schemas = try await session.tree()
            if expanded.isEmpty, let first = schemas.first { expanded = [first.schema] }
            state = .connected(version)
        } catch {
            await session?.close()
            session = nil
            state = .failed(error.localizedDescription)
        }
    }

    func reload() async {
        await session?.close()
        session = nil
        tables = [:]
        await connect()
    }

    func close() {
        let session = session
        Task { await session?.close() }
    }

    func table(_ schema: String, _ name: String) -> SQLTableState {
        let key = "\(schema).\(name)"
        if let state = tables[key] { return state }
        let state = SQLTableState(schema: schema, table: name)
        tables[key] = state
        return state
    }
}

/// Work on the page that one task at a time does: a new run stops the one before; cancelling stops the statement
/// on the server.
@MainActor
@Observable
final class SQLWork {
    private(set) var error: String?
    private(set) var isRunning = false
    private var running: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async throws -> Void) {
        running?.cancel()
        isRunning = true
        error = nil
        running = Task {
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { isRunning = false }
        }
    }

    func cancel() {
        running?.cancel()
        running = nil
        isRunning = false
    }
}

/// A table's page as the user left it: the filter, the page of rows, its columns and indexes.
@MainActor
@Observable
final class SQLTableState {
    let work = SQLWork()
    enum Section: String { case data, structure }

    let schema: String
    let table: String
    var section = Section.data
    var filter = ""
    var orderBy = ""
    var pageSize = 100
    private(set) var page = SQLSession.Page()
    private(set) var rows: SQLResult?
    private(set) var columns: [SQLSession.ColumnInfo]?
    private(set) var indexes: [SQLSession.IndexInfo]?

    init(schema: String, table: String) {
        self.schema = schema
        self.table = table
    }

    func load(_ session: SQLSession) {
        let (schema, table, page) = (schema, table, page)
        work.run { self.rows = try await session.rows(schema, table, page) }
    }

    /// The filter and order as written, from the first row.
    func apply(_ session: SQLSession) {
        page.filter = filter
        page.orderBy = orderBy
        page.limit = pageSize
        page.offset = 0
        load(session)
    }

    func go(to offset: Int, _ session: SQLSession) {
        page.offset = max(0, offset)
        load(session)
    }

    func loadStructure(_ session: SQLSession) {
        let (schema, table) = (schema, table)
        work.run {
            async let columns = session.columns(schema, table)
            async let indexes = session.indexes(schema, table)
            self.columns = try await columns
            self.indexes = try await indexes
        }
    }
}

@MainActor
@Observable
final class SQLConsoleState {
    let work = SQLWork()
    var text = ""
    var maxRows = 1_000
    private(set) var result: SQLResult?
    /// The result is the database's plan, not the statement's rows.
    private(set) var isPlan = false

    /// Runs the text; kept from writing — one statement, in a read-only transaction — when `readOnly`.
    func run(_ session: SQLSession, readOnly: Bool) {
        let (sql, maxRows) = (text, maxRows)
        work.run {
            self.result = readOnly ? try await session.readOnly(sql, maxRows: maxRows) : try await session.query(sql, maxRows: maxRows)
            self.isPlan = false
        }
    }

    func explain(_ session: SQLSession, readOnly: Bool) {
        let sql = text
        work.run {
            // EXPLAIN ANALYZE runs the statement.
            self.result = readOnly ? try await session.readOnly(sql, plan: true) : try await session.explain(sql)
            self.isPlan = true
        }
    }
}

extension SQLResult {
    var table: QueryTable { QueryTable(columns: columns.map(\.name), rows: rows) }
}

func copyAsTSV(_ table: QueryTable) {
    let clean = { (cell: String?) in (cell ?? "").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
    let lines = [table.columns.joined(separator: "\t")] + table.rows.map { $0.map(clean).joined(separator: "\t") }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
}

// MARK: Sidebar

/// A SQL database in the sidebar: its console, then its schemas with their tables and views.
struct SQLSidebarSection: View {
    @Bindable var browser: SQLBrowser
    /// Opens a page of the Databases page: the script editor, from the menus.
    var select: (DatabaseItem) -> Void = { _ in }
    /// Whether what is under its header shows; folded with the chevron before its name, as a Mongo connection is.
    @State private var expanded = true

    /// The engine and its version, as the server tells it ("PostgreSQL 16.4"), the engine's name alone until then.
    private var engineVersion: String {
        let title = browser.entry.connection.engine.title
        guard case .connected(let version) = browser.state, !version.isEmpty else { return title }
        return version.localizedCaseInsensitiveContains(title) ? version : "\(title) \(version)"
    }

    var body: some View {
        Section {
            if expanded {
                switch browser.state {
                case .connecting:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Connecting…").foregroundStyle(.secondary)
                    }
                case .failed:
                    EmptyView()
                case .connected:
                    Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                        .tag(DatabaseItem.server(connection: browser.name))
                        .help("The server's numbers, its replication or cluster and what runs on it now")
                    // No Query row, to keep the list short: a script runs from the menu of the connection or a table.
                    if browser.schemas.count == 1, let only = browser.schemas.first {
                        objects(of: only)
                    } else {
                        ForEach(browser.schemas) { schema in
                            DisclosureGroup(isExpanded: Binding(get: { browser.expanded.contains(schema.schema) },
                                                                set: { if $0 { browser.expanded.insert(schema.schema) } else { browser.expanded.remove(schema.schema) } })) {
                                objects(of: schema)
                            } label: {
                                Label {
                                    HStack {
                                        Text(verbatim: schema.schema)
                                        Spacer()
                                        Text(verbatim: "\(schema.objects.count)").font(.caption).foregroundStyle(.tertiary)
                                    }
                                } icon: {
                                    Image(systemName: "folder")
                                }
                            }
                        }
                    }
                }
            }
        } header: {
            ConnectionHeader(icon: "cylinder.split.1x2", name: browser.name, details: [engineVersion, browser.entry.connection.place], problem: { if case .failed(let message) = browser.state { message } else { nil } }(), isExpanded: $expanded) {
                Task { await browser.reload() }
            }
            .foldsWithTree($expanded)
            .onTreeAll { open in browser.expanded = open ? Set(browser.schemas.map(\.schema)) : [] }
            .contextMenu {
                runScript
                Divider()
                Button("Dump the Database…") { browser.dump() }
                    .disabled(!browser.canDump)
                Button("Restore a Dump…") { browser.restoreDump() }
                    .disabled(browser.entry.readOnly || browser.entry.connection.engine == .redis)
            }
        }
    }

    private func objects(of schema: SQLSession.Schema) -> some View {
        ForEach(schema.objects, id: \.name) { object in
            Label {
                Text(verbatim: object.name)
            } icon: {
                Image(systemName: object.kind == .view ? "eye" : "tablecells")
            }
            .tag(DatabaseItem.sqlTable(connection: browser.name, schema: schema.schema, table: object.name))
            .contextMenu { runScript }
        }
    }

    private var runScript: some View {
        Button("Run Script in \(browser.name)") { select(.sqlConsole(connection: browser.name)) }
            .disabled(browser.session == nil)
    }
}

// MARK: Table

/// A table: its rows a page at a time, filtered and ordered as written, or its columns and indexes.
struct SQLTablePage: View {
    let browser: SQLBrowser
    @Bindable var state: SQLTableState

    var body: some View {
        if let session = browser.session {
            VStack(spacing: 0) {
                header
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                switch state.section {
                case .data: SQLRowsView(state: state, session: session)
                case .structure: SQLStructureView(state: state, session: session)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "tablecells").foregroundStyle(.secondary)
            Text(verbatim: "\(state.schema).\(state.table)").font(.headline).textSelection(.enabled)
            Text(verbatim: browser.entry.connection.engine.title).foregroundStyle(.tertiary)
            if browser.entry.readOnly { ReadOnlyBadge() }
            Spacer()
            Picker("Section", selection: $state.section) {
                Text("Data").tag(SQLTableState.Section.data)
                Text("Structure").tag(SQLTableState.Section.structure)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct ReadOnlyBadge: View {
    var body: some View {
        Text("Read only")
            .font(.caption)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
            .help("The project's server for this database doesn't allow writes, so nothing is changed here either.")
    }
}

private struct SQLRowsView: View {
    @Bindable var state: SQLTableState
    let session: SQLSession
    @State private var picked: Int?

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.work.error {
                SQLProblem(text: error)
            } else if let rows = state.rows {
                HSplitView {
                    QueryTableView(table: rows.table, picked: $picked)
                        .frame(minWidth: 300, maxWidth: .infinity)
                    if let picked, rows.rows.indices.contains(picked) {
                        SQLRowDetail(columns: rows.columns, row: rows.rows[picked])
                            .frame(minWidth: 220, idealWidth: 320, maxWidth: 560)
                    }
                }
                .opacity(state.work.isRunning ? 0.5 : 1)
                .onChange(of: state.page) { picked = nil }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .task {
            if state.rows == nil { state.apply(session) }
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Text(verbatim: "WHERE").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
            TextField("Filter", text: $state.filter, prompt: Text(verbatim: "id > 100 AND status = 'new'"))
                .frame(minWidth: 200)
            Text(verbatim: "ORDER BY").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
            TextField("Order", text: $state.orderBy, prompt: Text(verbatim: "id DESC"))
                .frame(maxWidth: 180)
            Picker("Rows", selection: $state.pageSize) {
                ForEach([50, 100, 500, 1000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
            }
            .fixedSize()
            .help("Rows a page")
            if state.work.isRunning {
                Button("Stop") { state.work.cancel() }
            } else {
                Button("Apply", systemImage: "line.3.horizontal.decrease") { state.apply(session) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Show the rows that match (↩)")
            }
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12, design: .monospaced))
        .controlSize(.small)
        .onSubmit { state.apply(session) }
        .padding(10)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let rows = state.rows {
                let first = state.page.offset + 1
                let last = state.page.offset + rows.rows.count
                Group {
                    if rows.rows.isEmpty {
                        Text("No rows")
                    } else if let total = rows.total {
                        if rows.totalIsCapped { Text("\(first)–\(last) of \(total)+") } else { Text("\(first)–\(last) of \(total)") }
                    } else {
                        Text("\(first)–\(last)")
                    }
                }
                .monospacedDigit()
                Text(verbatim: "· \(rows.elapsedMS) ms").foregroundStyle(.tertiary)
                Spacer()
                Button {
                    state.go(to: state.page.offset - state.page.limit, session)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(state.page.offset == 0 || state.work.isRunning)
                .help("Previous page")
                .accessibilityLabel("Previous page")
                Button {
                    state.go(to: state.page.offset + state.page.limit, session)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(state.work.isRunning || rows.rows.count < state.page.limit || (!rows.totalIsCapped && rows.total.map { last >= $0 } == true))
                .help("Next page")
                .accessibilityLabel("Next page")
                Button("Copy as TSV") { copyAsTSV(rows.table) }
            } else {
                Spacer()
            }
            Button {
                state.load(session)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(state.work.isRunning)
            .help("Read again")
            .accessibilityLabel("Read again")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 24)
    }
}

/// The picked row, a column a line.
private struct SQLRowDetail: View {
    let columns: [SQLResult.Column]
    let row: [String?]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(columns.enumerated()), id: \.offset) { index, column in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: column.name).bold()
                            Text(verbatim: column.type).foregroundStyle(.tertiary)
                        }
                        if index < row.count, let value = row[index] {
                            Text(verbatim: value).textSelection(.enabled)
                        } else {
                            Text(verbatim: "NULL").foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
    }
}

private struct SQLStructureView: View {
    let state: SQLTableState
    let session: SQLSession

    var body: some View {
        Group {
            if let error = state.work.error {
                SQLProblem(text: error)
            } else if let columns = state.columns, let indexes = state.indexes {
                VSplitView {
                    QueryTableView(table: QueryTable(
                        columns: [String(localized: "Column"), String(localized: "Type"), String(localized: "Null"), String(localized: "Default"), String(localized: "Key")],
                        rows: columns.map { [$0.name, $0.type, $0.nullable ? "YES" : "NO", $0.default, $0.primaryKey ? "PRIMARY" : ""] }
                    ), picked: .constant(nil))
                    .frame(minHeight: 120)
                    QueryTableView(table: QueryTable(
                        columns: [String(localized: "Index"), String(localized: "Columns"), String(localized: "Unique"), String(localized: "Primary")],
                        rows: indexes.map { [$0.name, $0.columns, $0.unique ? "YES" : "", $0.primary ? "YES" : ""] }
                    ), picked: .constant(nil))
                    .frame(minHeight: 80)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if state.columns == nil { state.loadStructure(session) }
        }
    }
}

struct SQLProblem: View {
    let text: String

    var body: some View {
        ScrollView {
            Label {
                Text(verbatim: text).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.octagon.fill")
            }
            .foregroundStyle(StudioColor.failure)
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Console

/// SQL as typed, run on the database: what may write is asked about first, and not run at all where the
/// project's server doesn't allow writes.
struct SQLConsolePage: View {
    let browser: SQLBrowser
    @Bindable var state: SQLConsoleState
    @State private var asksToRun = false

    var body: some View {
        if let session = browser.session {
            VSplitView {
                editor(session)
                    .frame(minHeight: 90, idealHeight: 160)
                result
                    .frame(minHeight: 120)
            }
            .confirmationDialog("Run a statement that may change the database?", isPresented: $asksToRun) {
                Button("Run on “\(browser.name)”", role: .destructive) { state.run(session, readOnly: false) }
            } message: {
                Text("It doesn't start with SELECT, so it may write. It runs as the server's user, with no undo.")
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func editor(_ session: SQLSession) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(.secondary)
                Text(verbatim: browser.name).font(.headline)
                Text(verbatim: browser.entry.connection.engine.title).foregroundStyle(.tertiary)
                if browser.entry.readOnly { ReadOnlyBadge() }
                Spacer()
                Picker("At most", selection: $state.maxRows) {
                    ForEach([100, 1_000, 10_000], id: \.self) { Text("\($0) rows").tag($0) }
                }
                .fixedSize()
                .help("Rows read at most; the statement stops on the server after them")
                if state.work.isRunning {
                    Button("Stop") { state.work.cancel() }
                } else {
                    Button("Explain") { state.explain(session, readOnly: browser.entry.readOnly) }
                        .disabled(isEmpty)
                        .help("The database's plan for the statement")
                    Button("Run", systemImage: "play.fill") { run(session) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(isEmpty)
                        .help("Run the statement (⌘↩)")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            TextEditor(text: $state.text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 8)
                .accessibilityLabel("Query")
        }
    }

    private var isEmpty: Bool { state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// A read-only database's statements run kept from writing, and say so when they would write. Elsewhere one
    /// statement that reads runs at once; anything else — a write, or several statements — asks first.
    private func run(_ session: SQLSession) {
        if browser.entry.readOnly {
            state.run(session, readOnly: true)
        } else if SQLStatement.onlyReads(state.text), SQLGuard.statements(state.text, engine: browser.entry.connection.engine).count <= 1 {
            state.run(session, readOnly: false)
        } else {
            asksToRun = true
        }
    }

    @ViewBuilder private var result: some View {
        VStack(spacing: 0) {
            if state.work.isRunning {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = state.work.error {
                SQLProblem(text: error)
            } else if let result = state.result {
                if result.columns.isEmpty {
                    Group {
                        if let affected = result.affected {
                            Text("Done: \(affected) rows changed · \(result.elapsedMS) ms")
                        } else {
                            Text("Done · \(result.elapsedMS) ms")
                        }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    QueryTableView(table: result.table, picked: .constant(nil))
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    HStack(spacing: 6) {
                        if state.isPlan { Text("Plan") .bold() }
                        Text("\(result.rows.count) rows")
                        if result.truncated {
                            Text("— more were left unread").foregroundStyle(StudioColor.failure)
                        }
                        Text(verbatim: "· \(result.elapsedMS) ms").foregroundStyle(.tertiary)
                        Spacer()
                        Button("Copy as TSV") { copyAsTSV(result.table) }
                            .buttonStyle(.borderless)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                }
            } else {
                note("Write a query and press ⌘↩.").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
