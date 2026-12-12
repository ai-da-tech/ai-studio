import AgentKit
import AppKit
import Databases
import Kafka
import MCPKit
import Observation
import RabbitMQ
import S3
import Store
import StudioArt
import SwiftUI
import Terminals
import Vault

// MARK: SQL

struct SQLConsoleView: View {
    let server: DatabaseServer
    @Bindable var target: DatabaseTarget
    @State private var asksToRun = false

    var body: some View {
        // Not VSplitView: it can take more width than the page has and show its left part off the edge.
        RememberedSplit(storageKey: "SQLQueryOutcomeShare", minLeading: 80, minTrailing: 120, defaultFraction: 0.7, vertical: true) {
            HStack(alignment: .top, spacing: 0) {
                MongoPipelineEditor(text: $target.query, kind: nil, sql: true)
                    .padding(6)
                    .accessibilityLabel("Query")
                VStack(alignment: .trailing, spacing: 6) {
                    if target.isRunning {
                        Button("Stop") { target.cancel() }
                    } else {
                        Button {
                            if SQLStatement.onlyReads(target.query) { run() } else { asksToRun = true }
                        } label: {
                            Label("Run", systemImage: "play.fill")
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(target.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Run the query (⌘↩)")
                    }
                }
                .padding(8)
            }
        } trailing: {
            OutcomeView(target: target, empty: "Write a query and press ⌘↩.")
        }
        .confirmationDialog("Run a statement that may change the database?", isPresented: $asksToRun) {
            Button("Run on “\(server.name)”", role: .destructive, action: run)
        } message: {
            Text("It doesn't start with SELECT, so it may write. It runs as the server's user, with no undo.")
        }
    }

    private func run() {
        let sql = target.query.trimmingCharacters(in: .whitespacesAndNewlines)
        target.run { await server.query(sql) }
    }
}

// MARK: MongoDB

struct CollectionView: View {
    let server: DatabaseServer
    let database: String
    let collection: String
    @Bindable var target: DatabaseTarget
    @State private var asksToRun = false

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            OutcomeView(target: target, empty: "Press Find to see the documents.")
        }
        .task {
            if target.outcome == nil { find() }
        }
        .confirmationDialog("Run a pipeline that writes?", isPresented: $asksToRun) {
            Button("Run on “\(database).\(collection)”", role: .destructive, action: aggregate)
        } message: {
            Text("It has $out or $merge, which write its result into a collection.")
        }
    }

    private var bar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(verbatim: "\(database).\(collection)")
                    .font(.headline)
                if let count = target.count {
                    Text("\(count) documents").foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Query", selection: $target.aggregating) {
                    Text("Find").tag(false)
                    Text("Aggregate").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if target.aggregating {
                HStack(alignment: .top) {
                    TextEditor(text: $target.pipeline)
                        .font(.code())
                        .frame(height: 90)
                        .scrollContentBackground(.hidden)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("Pipeline")
                    runButton
                }
            } else {
                HStack(spacing: 8) {
                    field("Filter", text: $target.filter, prompt: "{ status: 'new' }")
                        .frame(minWidth: 200)
                    field("Sort", text: $target.sort, prompt: "{ _id: -1 }")
                        .frame(maxWidth: 160)
                    field("Fields", text: $target.projection, prompt: "{ name: 1 }")
                        .frame(maxWidth: 160)
                    Picker("Limit", selection: $target.limit) {
                        ForEach([20, 50, 100, 500, 1000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                    }
                    .fixedSize()
                    .help("At most this many documents")
                    runButton
                }
            }
        }
        .controlSize(.small)
        .padding(10)
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt))
            .font(.code())
            .textFieldStyle(.roundedBorder)
            .onSubmit(find)
            .help(title)
    }

    @ViewBuilder private var runButton: some View {
        if target.isRunning {
            Button("Stop") { target.cancel() }
        } else if target.aggregating {
            Button("Run", systemImage: "play.fill") {
                if target.pipeline.contains("$out") || target.pipeline.contains("$merge") { asksToRun = true } else { aggregate() }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .help("Run the pipeline (⌘↩)")
        } else {
            Button("Find", systemImage: "magnifyingglass", action: find)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Find the documents (↩)")
        }
    }

    private func find() {
        let (server, database, collection) = (server, database, collection)
        let (filter, sort, projection, limit) = (target.filter, target.sort, target.projection, target.limit)
        let target = target
        target.run { await server.find(database: database, collection: collection, filter: filter, sort: sort, projection: projection, limit: limit) }
        Task { target.setCount(try? await server.count(database: database, collection: collection, filter: filter)) }
    }

    private func aggregate() {
        let (server, database, collection, pipeline) = (server, database, collection, target.pipeline)
        target.run { await server.aggregate(database: database, collection: collection, pipeline: pipeline) }
    }
}

// MARK: Results

/// A query's outcome: rows or documents as a table — a document's whole JSON beside it when one is picked — or
/// what the database said.
struct OutcomeView: View {
    let target: DatabaseTarget
    let empty: LocalizedStringKey
    @State private var picked: Int?

    var body: some View {
        if target.isRunning {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch target.outcome {
            case nil:
                note(empty).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .done:
                Text("Done, no rows came back\(tookText).")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                said(message, color: StudioColor.failure)
            case .text(let text):
                said(text, color: .primary)
            case .rows(let table):
                withFooter(table, count: table.rows.count) {
                    QueryTableView(table: table, picked: .constant(nil))
                }
            case .documents(let raw):
                let documents = raw.map(MongoDocument.init)
                let table = QueryTable(columns: MongoDocument.columns(of: documents), rows: documents.map { document in
                    let fields = Dictionary(document.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
                    return MongoDocument.columns(of: documents).map { fields[$0] ?? nil }
                })
                withFooter(table, count: documents.count) {
                    // A plain stack, not HSplitView: AppKit's split view laid the grid out as wide as its rows.
                    HStack(spacing: 0) {
                        QueryTableView(table: table, picked: $picked)
                        if let picked, documents.indices.contains(picked) {
                            Rectangle().fill(StudioColor.hairline).frame(width: 1)
                            ScrollView {
                                MongoCodeText(text: documents[picked].pretty, delta: -1)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                            }
                            .frame(width: 340)
                        }
                    }
                    .onChange(of: raw) { picked = nil }
                }
            }
        }
    }

    private func said(_ text: String, color: Color) -> some View {
        ScrollView {
            Text(verbatim: text)
                .font(.code(-1))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
    }

    private func withFooter(_ table: QueryTable, count: Int, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            content()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Text("\(count) rows\(tookText)")
                Spacer()
                Button("Copy as TSV") { copy(table) }
                    .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
    }

    private var tookText: String {
        guard let took = target.took else { return "" }
        return " · " + took.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow, maximumUnitCount: 1))
    }

    private func copy(_ table: QueryTable) {
        let clean = { (cell: String?) in (cell ?? "").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        let lines = [table.columns.joined(separator: "\t")] + table.rows.map { $0.map(clean).joined(separator: "\t") }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

/// Rows in a grid that scrolls both ways; columns as wide as their content, up to a limit. A click picks a row.
struct QueryTableView: View {
    let table: QueryTable
    @Binding var picked: Int?
    /// More rows than this are not drawn; the count below says how many came.
    private let shownRows = 2_000

    var body: some View {
        let widths = columnWidths
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                Section {
                    ForEach(Array(table.rows.prefix(shownRows).enumerated()), id: \.offset) { index, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                                Group {
                                    if let cell {
                                        Text(verbatim: cell)
                                    } else {
                                        Text(verbatim: "NULL").foregroundStyle(.tertiary)
                                    }
                                }
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                            }
                        }
                        .frame(height: 20)
                        .background(background(index))
                        .contentShape(Rectangle())
                        .onTapGesture { picked = picked == index ? nil : index }
                    }
                } header: {
                    HStack(spacing: 0) {
                        ForEach(Array(table.columns.enumerated()), id: \.offset) { column, name in
                            Text(verbatim: name)
                                .bold()
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                        }
                    }
                    .frame(height: 22)
                    .background(.bar)
                }
            }
            .font(.code(-1))
            // As wide as its rows: a lazy stack takes the visible width, and rows wider than that were centred in it,
            // the first columns out of reach to the left.
            .frame(width: widths.reduce(0, +) + CGFloat(widths.count) * 12, alignment: .leading)
        }
        // Asks for no more than a pane's width: a scroll view's ideal is its content's, and a split view gave the grid all
        // of it — the page then grew wider than the window and showed centred with its first columns cut off.
        .frame(minWidth: 120, idealWidth: 300, maxWidth: .infinity)
    }

    private func background(_ index: Int) -> AnyShapeStyle {
        if picked == index { return AnyShapeStyle(StudioColor.accent.opacity(0.25)) }
        return index.isMultiple(of: 2) ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary.opacity(0.3))
    }

    /// The longest of the first rows (the bold header too) in the code font the grid is drawn in, between 40 and 320 —
    /// the editor's size changes it, so a fixed width a character cut values short at a bigger size.
    private var columnWidths: [CGFloat] {
        let font = CodeFont.ns(-1), bold = CodeFont.ns(-1, weight: .bold)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        return table.columns.indices.map { column in
            let longest = table.rows.prefix(200).map { ($0[column] ?? "NULL").count }.max() ?? 0
            let header = (table.columns[column] as NSString).size(withAttributes: [.font: bold]).width
            return min(320, max(40, ceil(max(CGFloat(longest) * advance, header)) + 2))
        }
    }
}
