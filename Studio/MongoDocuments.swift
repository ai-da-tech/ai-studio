import AppKit
import CodeEditing
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Documents

struct MongoDocumentsView: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState
    let session: MongoSession
    @State private var editing: EditedDocument?
    @State private var deleting: BSONDocument?

    struct EditedDocument: Identifiable {
        let id = UUID()
        /// Nil for a new document.
        let original: BSONDocument?
        var text: String
    }

    var body: some View {
        VStack(spacing: 0) {
            MongoQueryBar(state: state, apply: { state.apply($0, session) }, explain: { state.explainQuery(session) }) {
                state.query.skip = 0
                state.find(session)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            toolbar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                MongoProblem(text: error)
            } else if let found = state.found {
                if found.documents.isEmpty {
                    note("No documents match the filter.").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    MongoDocumentsResult(documents: found.documents, start: state.query.skip, look: state.look,
                                         actions: browser.connection.readOnly ? nil : actions)
                }
            } else if state.isRunning {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                note("Adjust the filter and press Find.").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if state.found == nil { state.find(session) }
            state.loadFields(session)
        }
        .sheet(item: $editing) { edited in
            MongoDocumentEditor(title: edited.original == nil ? Text("Insert Document") : Text("Edit Document"), text: edited.text) { text in
                try await save(text, replacing: edited.original)
            }
        }
        .confirmationDialog("Delete this document?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                guard let document = deleting, let id = document.idJSON else { return }
                let (database, collection) = (state.database, state.collection)
                state.run { state in
                    _ = try await session.delete(database, collection, id: id)
                    state.find(session)
                }
            }
        } message: {
            Text("\(deleting?.idText ?? "") is deleted from \(state.namespace) for good.")
        }
    }

    private var actions: MongoDocumentsResult.Actions {
        MongoDocumentsResult.Actions(
            edit: { editing = EditedDocument(original: $0, text: $0.shell) },
            delete: { deleting = $0 }
        )
    }

    private func save(_ text: String, replacing original: BSONDocument?) async throws {
        if let original, let id = original.idJSON {
            _ = try await session.replace(state.database, state.collection, id: id, with: text)
        } else {
            _ = try await session.insert(state.database, state.collection, documents: text)
        }
        state.find(session)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            if !browser.connection.readOnly {
                Button("Add Data", systemImage: "plus") { editing = EditedDocument(original: nil, text: "{\n  \n}") }
                    .help("Insert a document, or an array of them")
            }
            Picker("View", selection: $state.look) {
                Image(systemName: "list.bullet").help("List").tag(MongoCollectionState.Look.list)
                Image(systemName: "tablecells").help("Table").tag(MongoCollectionState.Look.table)
                Image(systemName: "curlybraces").help("JSON").tag(MongoCollectionState.Look.json)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            MongoExportMenu(state: state, pipeline: false, session: session, uri: browser.connection.uri)
            Spacer()
            status
            pagination
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .studioGlassBar()
    }

    @ViewBuilder private var status: some View {
        if state.isRunning {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Querying…")
                Button("Stop") { state.cancel() }.buttonStyle(.borderless)
            }
            .foregroundStyle(.secondary)
        } else if let found = state.found {
            Text(statusText(found)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func statusText(_ found: MongoSession.Found) -> String {
        var parts: [String] = []
        if let count = found.count {
            parts.append(found.countIsCapped ? String(localized: "more than \(count) matched") : String(localized: "\(count) matched"))
        }
        if let total = found.totalCount { parts.append(String(localized: "\(total) total")) }
        parts.append("\(found.elapsedMS) ms")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var pagination: some View {
        if let found = state.found, !found.documents.isEmpty || found.count != nil {
            let from = state.query.skip + 1
            let to = state.query.skip + found.documents.count
            let total = found.count ?? found.totalCount
            let hasMore = found.countIsCapped
                ? found.documents.count == state.query.limit
                : found.count.map { state.query.skip + found.documents.count < $0 } ?? (found.documents.count == state.query.limit)
            HStack(spacing: 4) {
                Text(total.map { "\(from)–\(to) of \($0)\(found.countIsCapped ? "+" : "")" } ?? "\(from)–\(to)").monospacedDigit()
                Button { state.page(0, session) } label: { Image(systemName: "chevron.backward.to.line") }
                    .disabled(state.query.skip == 0)
                    .help("First page")
                Button { state.page(state.query.skip - state.query.limit, session) } label: { Image(systemName: "chevron.backward") }
                    .disabled(state.query.skip == 0)
                    .help("Previous page")
                Button { state.page(state.query.skip + state.query.limit, session) } label: { Image(systemName: "chevron.forward") }
                    .disabled(!hasMore)
                    .help("Next page")
            }
            .buttonStyle(.borderless)
        }
    }
}

/// Filter on the first line; Project, Sort, Collation, Skip, Limit and Max Time under Options.
struct MongoQueryBar: View {
    @Bindable var state: MongoCollectionState
    let apply: (MongoQueryRecord) -> Void
    let explain: () -> Void
    let find: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                field("Filter", text: $state.query.filter, prompt: "{ field: 'value' }", completes: .filter)
                Button {
                    withAnimation(.snappy) { state.showsOptions.toggle() }
                } label: {
                    Label("Options", systemImage: state.showsOptions ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
                MongoQueryHistoryButton(kind: .find, connection: state.connection, database: state.database, collection: state.collection,
                                        current: { MongoQueryRecord(find: state.query, connection: state.connection, database: state.database, collection: state.collection) },
                                        apply: apply)
                Button("Reset") {
                    state.query = MongoSession.Query()
                    find()
                }
                .help("Clear the query bar and find again")
                Button("Explain", action: explain)
                    .help("How the server runs this query: the plan, the indexes it uses, what it reads, shard by shard on a cluster")
                Button("Find", action: find)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .help("Find the documents (⌘↩)")
            }
            if state.showsOptions {
                HStack(spacing: 8) {
                    field("Projection", text: $state.query.project, prompt: "{ field: 1 }", completes: .project)
                    field("Sort", text: $state.query.sort, prompt: "{ field: -1 }", completes: .sort)
                    field("Collation", text: $state.query.collation, prompt: "{ locale: 'en' }")
                }
                HStack(spacing: 8) {
                    number("Skip", value: $state.query.skip)
                    number("Limit", value: $state.query.limit)
                    number("Max Time MS", value: $state.query.maxTimeMS)
                    Spacer()
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, prompt: String, completes kind: MongoCompletion.Kind? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            if let kind {
                // Completion under the caret, as the mongo-compass extension has it: ↑↓, ↩ or ⇥, ⎋.
                MongoQueryField(text: text, prompt: prompt, kind: kind, fields: { [state] in state.completionFields }, submit: find)
                    .help("Fields and operators are offered as you type; ⎋ shows them, ↩ or ⇥ takes one")
            } else {
                TextField(title, text: text, prompt: Text(verbatim: prompt))
                    .font(.code())
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(find)
            }
        }
    }

    private func number(_ title: LocalizedStringKey, value: Binding<Int>) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            TextField(title, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(width: 80)
                .onSubmit(find)
        }
    }
}

/// Documents as a list of cards with their fields, as a table, or as mongosh writes them.
struct MongoDocumentsResult: View {
    struct Actions {
        let edit: (BSONDocument) -> Void
        let delete: (BSONDocument) -> Void
    }

    let documents: [BSONDocument]
    let start: Int
    let look: MongoCollectionState.Look
    /// Nil where documents can't be changed: read-only connections, aggregation results.
    let actions: Actions?

    var body: some View {
        switch look {
        case .list:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(documents.enumerated()), id: \.offset) { index, document in
                        card(document, index) { MongoFieldTree(fields: document.fields) }
                    }
                }
                .padding(12)
            }
        case .json:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(documents.enumerated()), id: \.offset) { index, document in
                        card(document, index) {
                            MongoCodeText(text: document.shell)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(12)
            }
        case .table:
            MongoTable(documents: documents, start: start, actions: actions)
        }
    }

    private func card(_ document: BSONDocument, _ index: Int, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(verbatim: "#\(start + index + 1)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                Text(verbatim: document.idText)
                    .font(.code(-1))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                documentButtons(document)
            }
            content()
        }
        .padding(10)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
    }

    @ViewBuilder fileprivate func documentButtons(_ document: BSONDocument) -> some View {
        HStack(spacing: 4) {
            if let actions {
                Button { actions.edit(document) } label: { Image(systemName: "pencil") }
                    .help("Edit document")
                    .accessibilityLabel("Edit document")
            }
            CopyIconButton(text: { document.shell }, help: "Copy document")
            if let actions {
                Button { actions.delete(document) } label: { Image(systemName: "trash") }
                    .help("Delete document")
                    .accessibilityLabel("Delete document")
            }
        }
        .buttonStyle(IconButtonStyle())
    }
}

/// A document's fields, key and value a line each, documents and arrays opened with their arrow.
struct MongoFieldTree: View {
    let fields: [(key: String, value: BSONValue)]
    var depth = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                MongoFieldRow(key: field.key, value: field.value, depth: depth)
            }
        }
    }
}

struct MongoFieldRow: View {
    let key: String
    let value: BSONValue
    let depth: Int
    @State private var isOpen = false

    var body: some View {
        let branch = value.kind == .document || value.kind == .array
        let text = value.summary
        // A long text — an XML or JSON in a string — opens with its arrow to all of it; three lines otherwise.
        let long = !branch && (text.count > 240 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 3)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 10)
                    .opacity(branch || long ? 1 : 0)
                Text(verbatim: key).foregroundStyle(.primary)
                Text(verbatim: ":").foregroundStyle(.secondary)
                Text(verbatim: text)
                    .foregroundStyle(MongoValueColor.of(value.kind))
                    .lineLimit(branch ? 1 : (long && isOpen ? nil : 3))
                    .fixedSize(horizontal: false, vertical: long && isOpen)
                    .textSelection(.enabled)
                    .help(Text(verbatim: long && !isOpen ? String(localized: "\(value.kind.rawValue) · \(text.count) characters: click to show all") : value.kind.rawValue))
                if long {
                    Spacer(minLength: 4)
                    CopyIconButton(text: { text }, help: "Copy the value")
                        .font(.system(size: 11))
                }
            }
            .font(.code())
            .padding(.leading, CGFloat(depth) * 16)
            .contentShape(Rectangle())
            .onTapGesture { if branch || long { isOpen.toggle() } }
            if branch, isOpen {
                MongoFieldTree(fields: value.children, depth: depth + 1)
            }
        }
    }
}

/// Values coloured by their type, as the extension does.
/// A value's colour by its type — the code editor's palette (JetBrainsTheme), so a string, a number, a date read
/// the same in a document, a table, a query being written and a file in the editor.
@MainActor
enum MongoValueColor {
    static func of(_ kind: BSONValue.Kind) -> Color {
        switch kind {
        case .document, .array, .other: .secondary
        default: Color(nsColor: ns(kind))
        }
    }

    static func ns(_ kind: BSONValue.Kind) -> NSColor {
        switch kind {
        case .string: JetBrainsTheme.color(for: .string)
        case .int32, .int64, .double, .decimal: JetBrainsTheme.color(for: .number)
        case .bool, .null: JetBrainsTheme.color(for: .keyword)
        case .objectId: JetBrainsTheme.color(for: .attribute)
        case .date, .timestamp: JetBrainsTheme.color(for: .variable)
        case .binary, .regex: JetBrainsTheme.color(for: .type)
        case .document, .array, .other: .secondaryLabelColor
        }
    }
}

/// Documents in a grid: the number, every top-level field, and the actions.
struct MongoTable: View {
    let documents: [BSONDocument]
    let start: Int
    let actions: MongoDocumentsResult.Actions?

    var body: some View {
        let columns = BSONDocument.columns(of: documents)
        let widths = widths(columns)
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                Section {
                    ForEach(Array(documents.enumerated()), id: \.offset) { index, document in
                        let values = Dictionary(document.fields.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
                        HStack(spacing: 0) {
                            Text(verbatim: "\(start + index + 1)")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .trailing)
                                .padding(.trailing, 8)
                            ForEach(Array(columns.enumerated()), id: \.offset) { column, name in
                                Group {
                                    if let value = values[name] {
                                        Text(verbatim: value.summary).foregroundStyle(MongoValueColor.of(value.kind))
                                    } else {
                                        Text(verbatim: "—").foregroundStyle(.tertiary)
                                    }
                                }
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                                .help(Text(verbatim: values[name]?.scalar ?? ""))
                            }
                            MongoDocumentsResult(documents: [], start: 0, look: .list, actions: actions)
                                .documentButtons(document)
                                .padding(.horizontal, 8)
                        }
                        .frame(height: 22)
                        .background(index.isMultiple(of: 2) ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary.opacity(0.3)))
                    }
                } header: {
                    HStack(spacing: 0) {
                        Text(verbatim: "#").frame(width: 44, alignment: .trailing).padding(.trailing, 8)
                        ForEach(Array(columns.enumerated()), id: \.offset) { column, name in
                            Text(verbatim: name)
                                .bold()
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                        }
                    }
                    .frame(height: 24)
                    .background(.bar)
                }
            }
            .font(.code(-1))
        }
    }

    private func widths(_ columns: [String]) -> [CGFloat] {
        columns.map { column in
            let longest = documents.prefix(200).compactMap { document in document.fields.first { $0.key == column }?.value.summary.count }.max() ?? 0
            return min(320, max(48, CGFloat(max(longest, column.count)) * 7))
        }
    }
}

/// A document's text as mongosh writes it, to insert or to change; it is saved as written, types included.
struct MongoDocumentEditor: View {
    let title: Text
    @State var text: String
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            title.font(.headline)
            MongoPipelineEditor(text: $text, kind: nil)
                .padding(6)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            }
            Text("Written as in mongosh: ObjectId('…'), ISODate('…'), NumberLong(…) keep their types.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    isSaving = true
                    error = nil
                    Task {
                        do {
                            try await save(text)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                        isSaving = false
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 700, minHeight: 440, idealHeight: 520)
    }
}

struct MongoProblem: View {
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
    }
}
