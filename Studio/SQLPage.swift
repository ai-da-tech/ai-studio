import AppKit
import Databases
import Kube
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
    // `-StudioSQLSection structure` opens tables on their structure, for screenshots.
    #if DEBUG
    var section = UserDefaults.standard.string(forKey: "StudioSQLSection").flatMap(Section.init(rawValue:)) ?? .data
    #else
    var section = Section.data
    #endif
    var filter = ""
    var orderBy = ""
    var pageSize = 100
    private(set) var page = SQLSession.Page()
    private(set) var rows: SQLResult?
    private(set) var structure: SQLTableStructure?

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

    /// The plan of the page as the filter and order now say, for the sheet; its failure says why.
    private(set) var plan: Result<SQLResult, any Error>?
    var planShown = false
    private var planning: Task<Void, Never>?

    func explain(_ session: SQLSession) {
        var page = page
        page.filter = filter
        page.orderBy = orderBy
        page.limit = pageSize
        page.offset = 0
        let (schema, table) = (schema, table)
        plan = nil
        planShown = true
        planning?.cancel()
        planning = Task {
            let result: Result<SQLResult, any Error>
            do { result = .success(try await session.explainRows(schema, table, page)) } catch { result = .failure(error) }
            if !Task.isCancelled { plan = result }
        }
    }

    func loadStructure(_ session: SQLSession) {
        let (schema, table) = (schema, table)
        work.run {
            self.structure = try await session.structure(schema, table)
        }
    }
}

@MainActor
@Observable
final class SQLConsoleState {
    let work = SQLWork()
    var text = ""
    var maxRows = 1_000
    struct SlowQuery: Identifiable {
        let id = UUID()
        let sql: String
        let duration: Duration
    }
    private(set) var slowQueries: [SlowQuery] = []
    private(set) var result: SQLResult?
    /// The result is the database's plan, not the statement's rows.
    private(set) var isPlan = false

    /// Runs the text; kept from writing — one statement, in a read-only transaction — when `readOnly`.
    func run(_ session: SQLSession, readOnly: Bool) {
        let (sql, maxRows) = (text, maxRows)
        work.run {
            let start = ContinuousClock.now
            defer {
                let duration = start.duration(to: .now)
                if duration >= .seconds(1) {
                    self.slowQueries.insert(SlowQuery(sql: sql, duration: duration), at: 0)
                    if self.slowQueries.count > 20 { self.slowQueries.removeLast() }
                }
            }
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
    private var expanded: Binding<Bool> { NavigatorFolding.shared.binding("db", browser.name) }

    /// The engine and its version, as the server tells it ("PostgreSQL 16.4"), the engine's name alone until then.
    private var engineVersion: String {
        let title = browser.entry.connection.engine.title
        guard case .connected(let version) = browser.state, !version.isEmpty else { return title }
        return version.localizedCaseInsensitiveContains(title) ? version : "\(title) \(version)"
    }

    var body: some View {
        DisclosureGroup(isExpanded: expanded) {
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
                // The console has a row, as Overview has: found by looking, not only in a menu.
                Label("Console", systemImage: "terminal")
                    .tag(DatabaseItem.sqlConsole(connection: browser.name))
                    .help("Write and run SQL on this server")
                if [.postgres, .mysql, .clickhouse, .mssql].contains(browser.entry.connection.engine) {
                    Label("Users & Roles", systemImage: "person.2")
                        .tag(DatabaseItem.sqlUsers(connection: browser.name))
                        .help("Who signs in, the roles and what each may do")
                }
                if [.postgres, .mysql, .mssql, .clickhouse].contains(browser.entry.connection.engine) {
                    Label("Replication", systemImage: "arrow.triangle.2.circlepath")
                        .tag(DatabaseItem.sqlReplication(connection: browser.name))
                        .help("Standbys and slots, or the source followed and the binary logs")
                }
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
        } label: {
            ConnectionHeader(icon: "cylinder.split.1x2", name: browser.name, details: [engineVersion, browser.entry.connection.place],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(), isExpanded: expanded, ownMenu: false) {
                Task { await browser.reload() }
            }
            .foldsWithTree(expanded)
            .onTreeAll { open in browser.expanded = open ? Set(browser.schemas.map(\.schema)) : [] }
            .contextMenu {
                runScript
                Divider()
                Button("Dump the Database…") { browser.dump() }
                    .disabled(!browser.canDump)
                Button("Restore a Dump…") { browser.restoreDump() }
                    .disabled(browser.entry.readOnly || browser.entry.connection.engine == .redis)
                RemoveConnectionButton(name: browser.name)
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
            Text(verbatim: "\(state.schema).\(state.table)").font(.callout.weight(.semibold)).textSelection(.enabled)
            Text(verbatim: browser.entry.connection.engine.title).foregroundStyle(.tertiary)
            if browser.entry.readOnly { ReadOnlyBadge() }
            Spacer()
            Picker("Section", selection: $state.section) {
                Text("Data").tag(SQLTableState.Section.data)
                Text("Structure").tag(SQLTableState.Section.structure)
            }
            .adaptiveSegmentedPicker()
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .studioGlassBar()
    }
}

/// A statement's plan as the database gives it, over the page it was asked from.
struct SQLPlanSheet: View {
    let title: String
    let plan: Result<SQLResult, any Error>?
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Explain").font(.headline)
                Text(verbatim: title).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                switch plan {
                case nil:
                    ProgressView()
                case .failure(let error):
                    SQLProblem(text: error.localizedDescription)
                case .success(let result) where result.columns.count == 1:
                    // PostgreSQL's, SQLite-like and ClickHouse's plans are one column of lines: read as text, whole.
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: result.rows.map { $0.first.flatMap { $0 } ?? "" }.joined(separator: "\n"))
                            .font(.code())
                            .textSelection(.enabled)
                            .fixedSize()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                case .success(let result):
                    QueryTableView(table: result.table, picked: .constant(nil))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                if case .success(let result) = plan {
                    Button("Copy as TSV") { copyAsTSV(result.table) }
                }
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 720, idealWidth: 860, minHeight: 420, idealHeight: 560)
    }
}

/// How every database page says its server is kept to reading: the same lock and words everywhere.
struct ReadOnlyBadge: View {
    var help: LocalizedStringKey = "The project's server for this database doesn't allow writes, so nothing is changed here either."

    var body: some View {
        Label("Read only", systemImage: "lock")
            .font(.caption)
            .foregroundStyle(.secondary)
            .help(help)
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
                // A plain stack, not HSplitView: AppKit's split view laid the grid out as wide as its rows, and the page
                // showed it shifted with the first columns out of reach.
                GeometryReader { pane in
                    let stacked = pane.size.width < 640
                    let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                    layout {
                        QueryTableView(table: rows.table, picked: $picked)
                        if let picked, rows.rows.indices.contains(picked) {
                            Rectangle().fill(StudioColor.hairline)
                                .frame(width: stacked ? nil : 1, height: stacked ? 1 : nil)
                            SQLRowDetail(columns: rows.columns, row: rows.rows[picked])
                                .frame(width: stacked ? nil : 320, height: stacked ? pane.size.height * 0.4 : nil)
                        }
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
            #if DEBUG
            // `-StudioSQLExplain YES` opens the page's plan at once, for screenshots.
            if UserDefaults.standard.bool(forKey: "StudioSQLExplain"), state.plan == nil { state.explain(session) }
            // `-StudioSQLPick 2` opens that row beside the grid.
            if let row = UserDefaults.standard.object(forKey: "StudioSQLPick") as? String, let index = Int(row) { picked = index }
            #endif
        }
        .sheet(isPresented: $state.planShown) {
            SQLPlanSheet(title: "\(state.schema).\(state.table)", plan: state.plan) { state.planShown = false }
        }
    }

    /// Fits the pane at any width: the fields give way (WHERE first keeps the most), the buttons keep their words — a bar
    /// wider than the pane widened the whole page, which then showed centred with its first columns cut off.
    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            barRow(compact: false)
            barRow(compact: true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { whereField; orderField }
                HStack(spacing: 8) { rowsPicker; Spacer(minLength: 0); actions }
            }
            .padding(10)
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
        .onSubmit { state.apply(session) }
    }

    private func barRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            whereField
            orderField
            if !compact { rowsPicker }
            actions
        }
        .padding(10)
    }

    private var whereField: some View {
        HStack(spacing: 8) {
            Text(verbatim: "WHERE").font(.code(0, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
            TextField("Filter", text: $state.filter, prompt: Text(verbatim: "id > 100 AND status = 'new'"))
                .font(.code())
                .frame(minWidth: 80, maxWidth: .infinity)
                .layoutPriority(1)
        }
    }

    private var orderField: some View {
        HStack(spacing: 8) {
            Text(verbatim: "ORDER BY").font(.code(0, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
            TextField("Order", text: $state.orderBy, prompt: Text(verbatim: "id DESC"))
                .font(.code())
                .frame(minWidth: 60, maxWidth: 180)
        }
    }

    private var rowsPicker: some View {
        Picker("Rows", selection: $state.pageSize) {
            ForEach([50, 100, 500, 1000], id: \.self) { Text("\($0) rows").tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Rows a page")
    }

    private var actions: some View {
        Group {
            if state.work.isRunning {
                Button("Stop") { state.work.cancel() }
            } else {
                Button("Explain") { state.explain(session) }
                    .help("The database's plan for these rows: the indexes it uses, what it reads")
                Button("Apply", systemImage: "line.3.horizontal.decrease") { state.apply(session) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Show the rows that match (⌘↩, or ↩ in a field)")
            }
        }
        .fixedSize()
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
        .frame(height: 28)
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
            .font(.code(-1))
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
            } else if let structure = state.structure {
                VStack(spacing: 0) {
                    summary(structure)
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    RememberedVSplit(storageKey: "SQLStructureIndexesShare", minTop: 120, minBottom: 100, defaultFraction: 0.42) {
                        columns(structure.columns)
                    } bottom: {
                        VStack(spacing: 0) {
                            HStack {
                                Text("Indexes").font(.headline)
                                if let since = structure.usageSince, structure.indexes.contains(where: { $0.scans != nil }) {
                                    Text("use counted since \(since.formatted(.dateTime.day().month(.abbreviated).year().hour().minute()))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            if structure.indexes.isEmpty {
                                note("No indexes on this table.").frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                indexes(structure.indexes)
                            }
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if state.structure == nil { state.loadStructure(session) }
        }
    }

    /// Rows, data and indexes in a line, with Refresh; and why a part is missing, when it is.
    private func summary(_ structure: SQLTableStructure) -> some View {
        HStack(spacing: 14) {
            fact("Columns", "\(structure.columns.count)")
            if let rows = structure.rows { fact("Rows", "≈ " + rows.formatted()) }
            if let data = structure.dataBytes { fact("Data", bytes(data)) }
            fact("Indexes", [String(structure.indexes.count), structure.indexBytes.map(bytes)].compactMap { $0 }.joined(separator: " · "))
            Spacer()
            if let problem = structure.statsError {
                Label("Some sizes or use can't be read", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(StudioColor.waiting)
                    .help(Text(verbatim: problem))
            }
            if state.work.isRunning { ProgressView().controlSize(.small) }
            Button("Refresh", systemImage: "arrow.clockwise") { state.loadStructure(session) }
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .studioGlassBar()
    }

    private func fact(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
        }
    }

    private func columns(_ columns: [SQLSession.ColumnInfo]) -> some View {
        Table(columns) {
            TableColumn("Column") { column in
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .opacity(column.primaryKey ? 1 : 0)
                        .help("Primary key")
                    Text(verbatim: column.name).font(.code(0, weight: column.primaryKey ? .semibold : .regular))
                }
            }
            .width(min: 140, ideal: 220)
            TableColumn("Type") { column in
                Text(verbatim: column.type).font(.code()).foregroundStyle(StudioColor.accent)
            }
            .width(min: 90, ideal: 160)
            TableColumn("Null") { column in
                Text(verbatim: column.nullable ? "NULL" : "NOT NULL").font(.caption).foregroundStyle(column.nullable ? .secondary : .primary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Default") { column in
                Text(verbatim: column.default ?? "—").font(.code())
                    .foregroundStyle(column.default == nil ? .tertiary : .secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: column.default ?? ""))
            }
            .width(min: 80, ideal: 220)
        }
        .alternatingRowBackgrounds(.disabled)
    }

    private func indexes(_ indexes: [SQLSession.IndexInfo]) -> some View {
        Table(indexes) {
            TableColumn("Name & Definition") { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: index.name).font(.code(weight: .medium))
                    Text(verbatim: definition(index)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(.vertical, 2)
                .help(Text(verbatim: index.columns))
            }
            .width(min: 200, ideal: 340)
            TableColumn("Type") { index in
                Text(verbatim: (index.kind ?? "—").uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 100)
            TableColumn("Size") { index in
                Text(verbatim: index.size.map(bytes) ?? "—").monospacedDigit()
            }
            .width(min: 60, ideal: 80)
            TableColumn("Usage") { index in
                Text(verbatim: index.scans.map { $0.formatted() } ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(index.scans == 0 && !index.primary && !index.unique ? AnyShapeStyle(StudioColor.waiting) : AnyShapeStyle(.primary))
                    .help(index.scans == 0 && !index.primary && !index.unique ? Text("Not used since counting began: a candidate to drop") : Text("Times queries used the index"))
            }
            .width(min: 70, ideal: 100)
            TableColumn("Properties") { index in
                HStack(spacing: 4) {
                    ForEach(properties(index), id: \.self) { MongoBadge(text: $0) }
                    if properties(index).isEmpty { Text(verbatim: "—").foregroundStyle(.tertiary) }
                }
                .help(Text(verbatim: index.partial.map { String(localized: "Partial: \($0)") } ?? ""))
            }
            .width(min: 90, ideal: 160)
            TableColumn("Status") { index in
                if index.valid == false {
                    MongoBadge(text: String(localized: "INVALID"), tint: StudioColor.failure)
                } else {
                    MongoBadge(text: String(localized: "READY"), tint: StudioColor.success)
                }
            }
            .width(min: 70, ideal: 90)
        }
        .alternatingRowBackgrounds(.disabled)
    }

    /// PostgreSQL's `btree (a, b)` without the kind, which has its own column.
    private func definition(_ index: SQLSession.IndexInfo) -> String {
        guard let kind = index.kind, index.columns.lowercased().hasPrefix(kind.lowercased() + " ") else { return index.columns }
        return String(index.columns.dropFirst(kind.count + 1))
    }

    private func properties(_ index: SQLSession.IndexInfo) -> [String] {
        var parts: [String] = []
        if index.primary { parts.append(String(localized: "PRIMARY")) }
        if index.unique, !index.primary { parts.append(String(localized: "UNIQUE")) }
        if index.partial != nil { parts.append(String(localized: "PARTIAL")) }
        return parts
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .memory)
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
            .font(.callout)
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
    private var production: Bool {
        (KubeEnvironment.classify(browser.name) ?? KubeEnvironment.classify(browser.entry.connection.place)) == .production
    }

    var body: some View {
        if let session = browser.session {
            // Not VSplitView: it can take more width than the page has and show its left part off the edge.
            RememberedSplit(storageKey: "SQLStatementResultShare", minLeading: 90, minTrailing: 120, defaultFraction: 0.7, vertical: true) {
                editor(session)
            } trailing: {
                result
            }
            .confirmationDialog("Run a statement that may change the database?", isPresented: $asksToRun) {
                Button("Run on “\(browser.name)”", role: .destructive) { state.run(session, readOnly: false) }
            } message: {
                if production {
                    Text("Production database. Review the statement before running it. Changes cannot be undone.")
                } else {
                    Text("This statement may change data and cannot be undone.")
                }
                Text(verbatim: String(state.text.prefix(500)))
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func editor(_ session: SQLSession) -> some View {
        VStack(spacing: 0) {
            FlowLayout(spacing: 6, centerVertically: true) {
                HStack(spacing: 5) {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                    Text(verbatim: browser.name).font(.callout.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle).help(Text(verbatim: browser.name))
                    Text(verbatim: browser.entry.connection.engine.title).foregroundStyle(.tertiary)
                    if browser.entry.readOnly { ReadOnlyBadge() }
                }
                if !state.slowQueries.isEmpty {
                    Menu {
                        ForEach(state.slowQueries) { item in
                            Button { state.text = item.sql } label: {
                                Text(verbatim: item.duration.formatted() + " · " + String(item.sql.prefix(80)))
                            }
                        }
                    } label: { Image(systemName: "clock.badge.exclamationmark") }
                    .fixedSize().help("Slow queries (1 s or longer)")
                }
                Picker("At most", selection: $state.maxRows) {
                    ForEach([100, 1_000, 10_000], id: \.self) { Text("\($0) rows").tag($0) }
                }
                .fixedSize()
                .help("Rows read at most; the statement stops on the server after them")
                if state.work.isRunning {
                    Button("Stop") { state.work.cancel() }
                } else {
                    Button("Explain") { state.explain(session, readOnly: browser.entry.readOnly || production) }
                        .disabled(isEmpty)
                        .help("The database's plan for the statement")
                    Button("Run", systemImage: "play.fill") { run(session) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(isEmpty)
                        .help("Run the statement (⌘↩)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .studioGlassBar()
            MongoPipelineEditor(text: $state.text, kind: nil, sql: true)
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
            state.run(session, readOnly: production)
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
                    .frame(height: 28)
                }
            } else {
                note("Write a query and press ⌘↩.").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
