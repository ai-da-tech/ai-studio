import AppKit
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

/// One MongoDB of the project, through the helper that carries the mongo-compass extension's core: its
/// databases and collections, read as the sidebar opens them.
@MainActor
@Observable
final class MongoBrowser {
    enum State { case connecting, connected(MongoSession.Server), failed(String) }

    let connection: ProjectMCP.MongoConnection
    private(set) var state = State.connecting
    private(set) var databases: [MongoSession.Database] = []
    /// Databases open in the sidebar: the one of a collection picked for the user opens too, so the pick shows.
    var expanded: Set<String> = []
    private(set) var collections: [String: [MongoSession.Collection]] = [:]
    private(set) var session: MongoSession?
    private var collectionStates: [String: MongoCollectionState] = [:]
    /// The databases folded away under the connection's header, kept between launches.
    var isCollapsed: Bool {
        didSet { UserDefaults.standard.set(isCollapsed, forKey: "MongoCollapsed." + connection.name) }
    }
    /// What the sidebar's filter keeps: databases, and collections already read, whose names hold it.
    var filter = ""
    /// The query page: a mongosh script, the database it runs in, and what it last gave.
    var script = ""
    var scriptDatabase: String?
    var scriptOutcome: MongoScript.Outcome?
    var scriptRun: Task<Void, Never>?
    /// A dump or a restore running, shown in a sheet with its output.
    var job: TerminalSession?
    /// What an import came to, or why a tool couldn't start.
    var message: String?

    init(_ connection: ProjectMCP.MongoConnection) {
        self.connection = connection
        isCollapsed = UserDefaults.standard.bool(forKey: "MongoCollapsed." + connection.name)
    }

    var shownDatabases: [MongoSession.Database] {
        let wanted = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return databases }
        return databases.filter { database in
            database.name.lowercased().contains(wanted) || (collections[database.name] ?? []).contains { $0.name.lowercased().contains(wanted) }
        }
    }

    func shownCollections(of database: String) -> [MongoSession.Collection] {
        let all = collections[database] ?? []
        let wanted = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty, !database.lowercased().contains(wanted) else { return all }
        return all.filter { $0.name.lowercased().contains(wanted) }
    }

    var name: String { connection.name }

    func connect() async {
        state = .connecting
        do {
            let session = MongoSession()
            self.session = session
            let server = try await session.connect(connection.uri)
            let found = try await session.databases()
            // The server's own databases last.
            let system: Set = ["admin", "config", "local"]
            databases = found.filter { !system.contains($0.name) } + found.filter { system.contains($0.name) }
            state = .connected(server)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func reload() async {
        await session?.close()
        session = nil
        collections = [:]
        await connect()
    }

    func close() {
        let session = session
        Task { await session?.close() }
    }

    func loadCollections(of database: String) async {
        guard collections[database] == nil, let session else { return }
        collections[database] = (try? await session.collections(in: database)) ?? []
    }

    func state(of database: String, _ collection: String) -> MongoCollectionState {
        let key = "\(database).\(collection)"
        if let state = collectionStates[key] { return state }
        let state = MongoCollectionState(database: database, collection: collection)
        #if DEBUG
        // `-StudioMongoSection validation` opens that section, for screenshots.
        if let wanted = UserDefaults.standard.string(forKey: "StudioMongoSection"), let section = MongoCollectionState.Section(rawValue: wanted) {
            state.section = section
        }
        // `-StudioMongoPipeline '[…]'` starts the aggregation with that pipeline, as stages.
        // (Read from the arguments: the defaults would take "[…]" for a property list.)
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "-StudioMongoFilter"), flag + 1 < arguments.count {
            state.query.filter = arguments[flag + 1]
        }
        if let flag = arguments.firstIndex(of: "-StudioMongoPipeline"), flag + 1 < arguments.count {
            let pipeline = arguments[flag + 1]
            state.pipeline = pipeline
            state.showStages(true)
        }
        #endif
        collectionStates[key] = state
        return state
    }

    var userDatabases: [MongoSession.Database] {
        databases.filter { !["admin", "config", "local"].contains($0.name) }
    }
}

/// What a collection's page holds while the user goes elsewhere and back: the query bar, the documents found,
/// the pipeline, the schema, the indexes and the plan.
@MainActor
@Observable
final class MongoCollectionState {
    enum Section: String, CaseIterable { case documents, aggregations, schema, validation, indexes, explain }
    enum Look: String { case list, table, json }

    let database: String
    let collection: String
    var section = Section.documents
    var look = Look.list
    var query = MongoSession.Query()
    var showsOptions = false
    var pipeline = "[\n  { $match: {} }\n]"
    var schemaSample = 1_000

    private(set) var found: MongoSession.Found?
    private(set) var aggregated: MongoSession.Found?
    private(set) var schema: MongoSession.Schema?
    private(set) var indexes: [MongoSession.Index]?
    private(set) var explained: MongoSession.Explain?
    /// The validation as the server has it, and as it's being edited.
    private(set) var savedValidation: MongoSession.Validation?
    var validation = MongoSession.Validation()
    /// Documents the edited rules turn away, once counted.
    private(set) var failing: Int?
    /// Field paths of a sample, for the query bar's completion.
    private(set) var completionFields: [MongoCompletion.Field] = []
    private var fieldsLoaded = false
    /// The pipeline's stages while the builder is open; nil when the pipeline is edited as text.
    var stages: [MongoStage]?
    private(set) var previews: [MongoStage.ID: StagePreview] = [:]
    private(set) var exportStatus: String?
    private(set) var isExporting = false
    private var exporting: Task<Void, Never>?
    private(set) var error: String?
    private(set) var isRunning = false
    private var running: Task<Void, Never>?

    init(database: String, collection: String) {
        self.database = database
        self.collection = collection
    }

    var namespace: String { "\(database).\(collection)" }

    /// Runs `work`; its failure shows on the page. A new run stops the one before.
    func run(_ work: @escaping @MainActor (MongoCollectionState) async throws -> Void) {
        running?.cancel()
        isRunning = true
        error = nil
        running = Task {
            do {
                try await work(self)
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

    func find(_ session: MongoSession) {
        let (database, collection, query) = (database, collection, query)
        run { state in state.found = try await session.find(database, collection, query) }
    }

    func page(_ skip: Int, _ session: MongoSession) {
        query.skip = max(0, skip)
        find(session)
    }

    func aggregate(_ session: MongoSession) {
        let (database, collection, pipeline, limit, maxTime) = (database, collection, pipeline, query.limit, query.maxTimeMS)
        run { state in state.aggregated = try await session.aggregate(database, collection, pipeline: pipeline, limit: limit, maxTimeMS: maxTime) }
    }

    func analyze(_ session: MongoSession) {
        let (database, collection, filter, sample) = (database, collection, query.filter, schemaSample)
        run { state in state.schema = try await session.schema(database, collection, filter: filter, sampleSize: sample) }
    }

    func loadIndexes(_ session: MongoSession) {
        let (database, collection) = (database, collection)
        run { state in state.indexes = try await session.indexes(database, collection) }
    }

    func explain(_ session: MongoSession) {
        let (database, collection, query) = (database, collection, query)
        run { state in state.explained = try await session.explain(database, collection, query) }
    }

    func show(_ message: String) { error = message }

    // MARK: Validation

    func loadValidation(_ session: MongoSession) {
        let (database, collection) = (database, collection)
        run { state in
            let loaded = try await session.validation(database, collection)
            state.savedValidation = loaded
            state.validation = loaded
            state.failing = nil
        }
    }

    /// Rules written from a sample's schema, into the editor; nothing is saved yet.
    func generateValidation(_ session: MongoSession) {
        let (database, collection, sample) = (database, collection, schemaSample)
        run { state in
            let schema = try await session.schema(database, collection, filter: "", sampleSize: sample)
            state.validation.validator = MongoSession.validator(from: schema)
            state.failing = nil
        }
    }

    func countFailing(_ session: MongoSession) {
        let (database, collection, validator) = (database, collection, validation.validator)
        run { state in state.failing = try await session.failingValidation(database, collection, validator: validator) }
    }

    func saveValidation(_ session: MongoSession) {
        let (database, collection, validation) = (database, collection, validation)
        run { state in
            try await session.setValidation(database, collection, validation)
            let loaded = try await session.validation(database, collection)
            state.savedValidation = loaded
            state.validation = loaded
        }
    }

    // MARK: Completion

    func loadFields(_ session: MongoSession) {
        guard !fieldsLoaded else { return }
        fieldsLoaded = true
        let (database, collection) = (database, collection)
        Task { completionFields = (try? await session.fieldPaths(database, collection)) ?? [] }
    }

    // MARK: Pipeline builder

    struct StagePreview {
        var documents: [BSONDocument] = []
        var error: String?
        var isLoading = true
    }

    /// Opens the builder on the pipeline's text, or goes back to the text.
    func showStages(_ shown: Bool) {
        guard shown else {
            stages = nil
            previews = [:]
            return
        }
        do {
            stages = try MongoStage.parse(pipeline)
        } catch {
            show(error.localizedDescription)
        }
    }

    /// The text follows the builder.
    func stagesChanged() {
        guard let stages else { return }
        pipeline = MongoStage.pipeline(stages)
    }

    /// The first documents out of the stage, from the enabled stages up to it.
    func preview(_ stage: MongoStage, _ session: MongoSession) {
        guard let stages, let index = stages.firstIndex(where: { $0.id == stage.id }) else { return }
        let texts = stages[...index].filter(\.isEnabled).map(\.text)
        let (database, collection, id) = (database, collection, stage.id)
        previews[id] = StagePreview()
        Task {
            do {
                previews[id] = StagePreview(documents: try await session.preview(database, collection, stages: texts).documents, isLoading: false)
            } catch {
                previews[id] = StagePreview(error: error.localizedDescription, isLoading: false)
            }
        }
    }

    func hidePreview(_ stage: MongoStage) { previews[stage.id] = nil }

    // MARK: Export

    /// Writes what the filter (or the pipeline) finds into a file the user picks.
    func export(_ format: MongoSession.ExportFormat, pipeline usesPipeline: Bool, _ session: MongoSession) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = collection + "." + (format == .csv ? "csv" : format == .json ? "json" : "jsonl")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let (database, collection, query, pipeline) = (database, collection, query, usesPipeline ? pipeline : nil)
        exporting?.cancel()
        isExporting = true
        exportStatus = String(localized: "Exporting…")
        exporting = Task {
            do {
                let count = try await session.export(database, collection, query: query, pipeline: pipeline, format: format, to: url) { count in
                    Task { @MainActor in if self.isExporting { self.exportStatus = String(localized: "Exporting… \(count)") } }
                }
                exportStatus = String(localized: "Exported \(count) to \(url.lastPathComponent)")
            } catch is CancellationError {
                exportStatus = String(localized: "Export stopped")
            } catch {
                exportStatus = nil
                show(error.localizedDescription)
            }
            isExporting = false
        }
    }

    func stopExport() {
        exporting?.cancel()
    }
}

// MARK: The collection

/// A collection as the mongo-compass extension shows it: the namespace and its sections, Documents first.
struct MongoCollectionPage: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState

    var body: some View {
        if let session = browser.session {
            VStack(spacing: 0) {
                header
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                switch state.section {
                case .documents: MongoDocumentsView(browser: browser, state: state, session: session)
                case .aggregations: MongoAggregationView(browser: browser, state: state, session: session)
                case .schema: MongoSchemaView(state: state, session: session)
                case .validation: MongoValidationView(browser: browser, state: state, session: session)
                case .indexes: MongoIndexesView(browser: browser, state: state, session: session)
                case .explain: MongoExplainView(state: state, session: session)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The namespace and the tabs on one line when both fit whole; on a narrow page the tabs go under the name.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                title.fixedSize()
                Spacer(minLength: 10)
                tabs
            }
            VStack(alignment: .leading, spacing: 8) {
                title
                tabs
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var title: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.doc").foregroundStyle(.secondary)
            Text(verbatim: state.namespace).font(.headline).textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: state.namespace))
            if browser.connection.readOnly {
                Text("Read only")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .help("The project's MongoDB server is set read-only, so nothing is changed here either.")
            }
        }
    }

    private var tabs: some View {
        Picker("Section", selection: $state.section) {
            Text("Documents").tag(MongoCollectionState.Section.documents)
            Text("Aggregations").tag(MongoCollectionState.Section.aggregations)
            Text("Schema").tag(MongoCollectionState.Section.schema)
            Text("Validation").tag(MongoCollectionState.Section.validation)
            Text("Indexes").tag(MongoCollectionState.Section.indexes)
            Text("Explain").tag(MongoCollectionState.Section.explain)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

// MARK: Documents

private struct MongoDocumentsView: View {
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
            MongoQueryBar(state: state) { state.query.skip = 0; state.find(session) }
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
            MongoExportMenu(state: state, pipeline: false, session: session)
            Spacer()
            status
            pagination
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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
private struct MongoQueryBar: View {
    @Bindable var state: MongoCollectionState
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
                Button("Reset") {
                    state.query = MongoSession.Query()
                    find()
                }
                .help("Clear the query bar and find again")
                Button("Find", action: find)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .help("Find the documents (⌘↩)")
            }
            if state.showsOptions {
                HStack(spacing: 8) {
                    field("Project", text: $state.query.project, prompt: "{ field: 1 }", completes: .project)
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
                    .font(.system(size: 12, design: .monospaced))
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
                            Text(verbatim: document.shell)
                                .font(.system(size: 12, design: .monospaced))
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
                    .font(.system(size: 11, design: .monospaced))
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
        HStack(spacing: 10) {
            if let actions {
                Button { actions.edit(document) } label: { Image(systemName: "pencil") }
                    .help("Edit document")
                    .accessibilityLabel("Edit document")
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(document.shell, forType: .string)
            } label: {
                Image(systemName: "doc.on.clipboard")
            }
            .help("Copy document")
            .accessibilityLabel("Copy document")
            if let actions {
                Button { actions.delete(document) } label: { Image(systemName: "trash") }
                    .help("Delete document")
                    .accessibilityLabel("Delete document")
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
    }
}

/// A document's fields, key and value a line each, documents and arrays opened with their arrow.
private struct MongoFieldTree: View {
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

private struct MongoFieldRow: View {
    let key: String
    let value: BSONValue
    let depth: Int
    @State private var isOpen = false

    var body: some View {
        let branch = value.kind == .document || value.kind == .array
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 10)
                    .opacity(branch ? 1 : 0)
                Text(verbatim: key).foregroundStyle(.primary)
                Text(verbatim: ":").foregroundStyle(.secondary)
                Text(verbatim: value.summary)
                    .foregroundStyle(MongoValueColor.of(value.kind))
                    .lineLimit(branch ? 1 : 3)
                    .textSelection(.enabled)
                    .help(Text(verbatim: value.kind.rawValue))
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.leading, CGFloat(depth) * 16)
            .contentShape(Rectangle())
            .onTapGesture { if branch { isOpen.toggle() } }
            if branch, isOpen {
                MongoFieldTree(fields: value.children, depth: depth + 1)
            }
        }
    }
}

/// Values coloured by their type, as the extension does.
enum MongoValueColor {
    static func of(_ kind: BSONValue.Kind) -> Color {
        switch kind {
        case .string: Color(red: 0.36, green: 0.66, blue: 0.40)
        case .int32, .int64, .double, .decimal: Color(red: 0.38, green: 0.58, blue: 0.93)
        case .objectId, .binary: Color(red: 0.80, green: 0.47, blue: 0.20)
        case .date, .timestamp: Color(red: 0.70, green: 0.45, blue: 0.85)
        case .bool, .null: Color(red: 0.85, green: 0.40, blue: 0.45)
        case .regex: Color(red: 0.80, green: 0.60, blue: 0.20)
        case .document, .array, .other: .secondary
        }
    }
}

/// Documents in a grid: the number, every top-level field, and the actions.
private struct MongoTable: View {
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
            .font(.system(size: 11, design: .monospaced))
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
private struct MongoDocumentEditor: View {
    let title: Text
    @State var text: String
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            title.font(.headline)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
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
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 700, minHeight: 440, idealHeight: 520)
    }
}

private struct MongoProblem: View {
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
    }
}

// MARK: Aggregations

private struct MongoAggregationView: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState
    let session: MongoSession
    @State private var asksToRun = false

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Pipeline").font(.subheadline.bold())
                    Picker("Edit as", selection: Binding(get: { state.stages != nil }, set: { state.showStages($0) })) {
                        Text("Text").tag(false)
                        Text("Stages").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Write the pipeline as mongosh text, or build it stage by stage with each stage's output")
                    if state.stages == nil {
                        Text("An array of stages, as in mongosh").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MongoExportMenu(state: state, pipeline: true, session: session)
                    if state.isRunning {
                        Button("Stop") { state.cancel() }
                    }
                    Button("Run", systemImage: "play.fill") {
                        if writes { asksToRun = true } else { state.aggregate(session) }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(writes && browser.connection.readOnly)
                    .help(writes && browser.connection.readOnly ? Text("$out and $merge write, and this connection is read-only") : Text("Run the pipeline (⌘↩)"))
                }
                .controlSize(.small)
                if state.stages != nil {
                    MongoStagesView(state: state, session: session)
                } else {
                    MongoPipelineEditor(text: $state.pipeline, fields: { [state] in state.completionFields })
                        .padding(6)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("Pipeline")
                }
            }
            .padding(12)
            .frame(minHeight: 140, idealHeight: 220)
            VStack(spacing: 0) {
                if let error = state.error {
                    MongoProblem(text: error)
                } else if let result = state.aggregated {
                    HStack {
                        Text("First \(state.query.limit) results · \(result.elapsedMS) ms").foregroundStyle(.secondary)
                        Spacer()
                        Picker("View", selection: $state.look) {
                            Image(systemName: "list.bullet").tag(MongoCollectionState.Look.list)
                            Image(systemName: "tablecells").tag(MongoCollectionState.Look.table)
                            Image(systemName: "curlybraces").tag(MongoCollectionState.Look.json)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    MongoDocumentsResult(documents: result.documents, start: 0, look: state.look, actions: nil)
                } else if state.isRunning {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    note("Write a pipeline and press ⌘↩.").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 160)
        }
        .task { state.loadFields(session) }
        .confirmationDialog("Run a pipeline that writes?", isPresented: $asksToRun) {
            Button("Run on “\(state.namespace)”", role: .destructive) { state.aggregate(session) }
        } message: {
            Text("It has $out or $merge, which write its result into a collection.")
        }
    }

    private var writes: Bool { state.pipeline.contains("$out") || state.pipeline.contains("$merge") }
}

/// Export of what the filter or the pipeline finds: JSON, JSON Lines or CSV, into a file the user picks.
private struct MongoExportMenu: View {
    let state: MongoCollectionState
    let pipeline: Bool
    let session: MongoSession

    var body: some View {
        HStack(spacing: 6) {
            if let status = state.exportStatus {
                Text(verbatim: status).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            if state.isExporting {
                Button("Stop") { state.stopExport() }.buttonStyle(.borderless)
            } else {
                Menu {
                    Button("JSON") { state.export(.json, pipeline: pipeline, session) }
                    Button("JSON Lines") { state.export(.jsonLines, pipeline: pipeline, session) }
                    Button("CSV") { state.export(.csv, pipeline: pipeline, session) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(pipeline ? Text("Write all the pipeline's results into a file") : Text("Write all the documents the filter finds into a file, with Project and Sort"))
            }
        }
    }
}

/// The pipeline stage by stage, as Compass builds it: each stage's operator and value, on or off, moved, and the
/// first documents out of it. The pipeline's text follows.
private struct MongoStagesView: View {
    @Bindable var state: MongoCollectionState
    let session: MongoSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array((state.stages ?? []).enumerated()), id: \.element.id) { index, stage in
                    card(index, stage)
                }
                Menu {
                    ForEach(MongoStage.catalog, id: \.name) { item in
                        Button {
                            state.stages?.append(MongoStage(name: item.name, body: item.body))
                            state.stagesChanged()
                        } label: {
                            Text(verbatim: "\(item.name) — \(item.detail)")
                        }
                    }
                } label: {
                    Label("Add Stage", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.vertical, 4)
        }
    }

    private func card(_ index: Int, _ stage: MongoStage) -> some View {
        let binding = Binding<MongoStage>(
            get: { state.stages?.first { $0.id == stage.id } ?? stage },
            set: { changed in
                guard let at = state.stages?.firstIndex(where: { $0.id == stage.id }) else { return }
                state.stages?[at] = changed
                state.stagesChanged()
            })
        let count = state.stages?.count ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("On", isOn: binding.isEnabled)
                    .labelsHidden()
                    .help("Leave the stage out of the pipeline without losing it")
                Text(verbatim: "\(index + 1)").foregroundStyle(.secondary).monospacedDigit()
                Picker("Stage", selection: binding.name) {
                    ForEach(MongoStage.catalog.map(\.name) + (MongoStage.catalog.contains { $0.name == stage.name } ? [] : [stage.name]), id: \.self) { name in
                        Text(verbatim: name).tag(name)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button {
                    if state.previews[stage.id] == nil { state.preview(stage, session) } else { state.hidePreview(stage) }
                } label: { Image(systemName: state.previews[stage.id] == nil ? "eye" : "eye.slash") }
                    .help("The first documents out of this stage")
                    .accessibilityLabel("Preview")
                Button { move(stage, by: -1) } label: { Image(systemName: "arrow.up") }
                    .disabled(index == 0)
                    .help("Move Up")
                    .accessibilityLabel("Move Up")
                Button { move(stage, by: 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(index == count - 1)
                    .help("Move Down")
                    .accessibilityLabel("Move Down")
                Button {
                    state.stages?.removeAll { $0.id == stage.id }
                    state.hidePreview(stage)
                    state.stagesChanged()
                } label: { Image(systemName: "trash") }
                    .help("Remove the Stage")
                    .accessibilityLabel("Remove the Stage")
            }
            .buttonStyle(.borderless)
            MongoPipelineEditor(text: binding.body, fields: { [state] in state.completionFields },
                                contextPrefix: { "[{ \(binding.wrappedValue.name): " })
                .frame(minHeight: 44, idealHeight: CGFloat(min(8, stage.body.split(separator: "\n").count + 1)) * 16)
                .fixedSize(horizontal: false, vertical: true)
                .padding(4)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 5))
                .opacity(stage.isEnabled ? 1 : 0.5)
            if let preview = state.previews[stage.id] {
                if preview.isLoading {
                    ProgressView().controlSize(.small)
                } else if let error = preview.error {
                    Text(verbatim: error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                } else {
                    Text("First \(preview.documents.count) documents out").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: preview.documents.map(\.shell).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(12)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(8)
        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 6))
    }

    private func move(_ stage: MongoStage, by offset: Int) {
        guard var stages = state.stages, let at = stages.firstIndex(where: { $0.id == stage.id }), stages.indices.contains(at + offset) else { return }
        stages.swapAt(at, at + offset)
        state.stages = stages
        state.stagesChanged()
    }
}

// MARK: Validation

/// The collection's validation rules: read, written by hand or from the schema of a sample, checked against the
/// documents there, and saved with collMod after asking.
private struct MongoValidationView: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState
    let session: MongoSession
    @State private var asksToSave = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("Level", selection: $state.validation.level) {
                    Text(verbatim: "strict").tag("strict")
                    Text(verbatim: "moderate").tag("moderate")
                    Text(verbatim: "off").tag("off")
                }
                .fixedSize()
                .help("strict checks every insert and update; moderate leaves documents that already broke the rules alone")
                Picker("Action", selection: $state.validation.action) {
                    Text(verbatim: "error").tag("error")
                    Text(verbatim: "warn").tag("warn")
                }
                .fixedSize()
                .help("error turns a write away; warn lets it in and logs it")
                Spacer()
                Button("Generate from Schema") { state.generateValidation(session) }
                    .help("Write $jsonSchema rules from a sample of the documents: their fields, types and the fields all of them have")
                Button("Check Documents") { state.countFailing(session) }
                    .help("Count the documents these rules would turn away")
                Button("Revert") { state.loadValidation(session) }
                    .disabled(state.savedValidation == state.validation)
                Button("Save") { asksToSave = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(browser.connection.readOnly || state.savedValidation == nil || state.savedValidation == state.validation)
                    .help(browser.connection.readOnly ? Text("This connection is read-only") : Text("Set these rules on the collection"))
            }
            .controlSize(.small)
            TextEditor(text: $state.validation.validator)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Validator")
                .overlay(alignment: .topLeading) {
                    if state.validation.validator.isEmpty {
                        Text("No rules: any document goes in. Write a query such as { $jsonSchema: { … } }, or generate one from the schema.")
                            .foregroundStyle(.tertiary)
                            .padding(11)
                            .allowsHitTesting(false)
                    }
                }
            HStack {
                if let error = state.error {
                    Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
                } else if state.isRunning {
                    ProgressView().controlSize(.small)
                } else if let failing = state.failing {
                    Text(failing == 0 ? String(localized: "Every document passes these rules.") : String(localized: "\(failing) documents don't pass these rules."))
                        .foregroundStyle(failing == 0 ? Color.secondary : StudioColor.waiting)
                }
                Spacer()
            }
            .font(.caption)
        }
        .padding(12)
        .task { if state.savedValidation == nil { state.loadValidation(session) } }
        .confirmationDialog("Set these validation rules?", isPresented: $asksToSave) {
            Button("Save on “\(state.namespace)”") { state.saveValidation(session) }
        } message: {
            Text("From now on inserts and updates of \(state.namespace) are checked against them.")
        }
    }
}

// MARK: Schema

private struct MongoSchemaView: View {
    @Bindable var state: MongoCollectionState
    let session: MongoSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Sample")
                    .foregroundStyle(.secondary)
                Picker("Sample", selection: $state.schemaSample) {
                    ForEach([100, 1_000, 5_000, 10_000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                if !state.query.filter.isEmpty {
                    Text("of documents matching \(state.query.filter)").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let schema = state.schema {
                    Text("\(schema.sampledDocuments) sampled · \(schema.fields.count) fields · \(schema.elapsedMS) ms").foregroundStyle(.secondary)
                }
                Button("Analyze") { state.analyze(session) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                MongoProblem(text: error)
            } else if state.isRunning {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let schema = state.schema {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(schema.suggestions, id: \.self) { suggestion in
                            Label(suggestion, systemImage: "lightbulb").font(.caption)
                        }
                        ForEach(flattened(schema.fields)) { field in
                            fieldRow(field)
                        }
                    }
                    .padding(12)
                }
            } else {
                note("Analyze a sample of the collection to see its fields and their types.").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func flattened(_ fields: [MongoSession.Schema.Field]) -> [MongoSession.Schema.Field] {
        fields.flatMap { field in [field] + flattened(field.types.flatMap { $0.fields ?? [] }) }
    }

    private func fieldRow(_ field: MongoSession.Schema.Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: field.path).font(.system(size: 12, design: .monospaced)).bold()
                Spacer()
                Text(verbatim: field.probability.formatted(.percent.precision(.fractionLength(0)))).foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { geometry in
                HStack(spacing: 1) {
                    ForEach(field.types) { type in
                        Rectangle()
                            .fill(MongoValueColor.of(BSONValue.Kind(rawValue: type.name) ?? .other).opacity(0.8))
                            .frame(width: max(2, geometry.size.width * type.probability))
                            .help(Text(verbatim: "\(type.name) \(type.probability.formatted(.percent.precision(.fractionLength(0))))"))
                    }
                }
            }
            .frame(height: 6)
            .clipShape(Capsule())
            HStack(spacing: 12) {
                ForEach(field.types) { type in
                    Text(verbatim: describe(type)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
    }

    private func describe(_ type: MongoSession.Schema.FieldType) -> String {
        var parts = ["\(type.name) \(type.probability.formatted(.percent.precision(.fractionLength(0))))"]
        if let min = type.min, let max = type.max { parts.append("\(min) … \(max)") }
        if let minLength = type.minLength, let maxLength = type.maxLength { parts.append(String(localized: "length \(minLength)–\(maxLength)")) }
        if let unique = type.unique { parts.append(String(localized: "\(unique) unique")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: Indexes

private struct MongoIndexesView: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState
    let session: MongoSession
    @State private var creates = false
    @State private var dropping: MongoSession.Index?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let indexes = state.indexes { Text("\(indexes.count) indexes").foregroundStyle(.secondary) }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { state.loadIndexes(session) }
                if !browser.connection.readOnly {
                    Button("Create Index…", systemImage: "plus") { creates = true }
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                MongoProblem(text: error)
            } else if let indexes = state.indexes {
                Table(indexes) {
                    TableColumn("Name") { Text(verbatim: $0.name).font(.system(size: 12, design: .monospaced)) }
                    TableColumn("Keys") { Text(verbatim: $0.key).font(.system(size: 12, design: .monospaced)) }
                    TableColumn("Properties") { Text(verbatim: properties($0)).foregroundStyle(.secondary) }
                    TableColumn("Usage") { index in
                        Text(verbatim: index.ops.map { "\(Int($0))" } ?? "—").monospacedDigit()
                            .help(Text(verbatim: index.since.map { String(localized: "Since \($0)") } ?? ""))
                    }
                    .width(70)
                    TableColumn("") { index in
                        if index.name != "_id_", !browser.connection.readOnly {
                            Button { dropping = index } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Drop index")
                        }
                    }
                    .width(30)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { if state.indexes == nil { state.loadIndexes(session) } }
        .sheet(isPresented: $creates) {
            MongoIndexEditor { keys, options in
                _ = try await session.createIndex(state.database, state.collection, keys: keys, options: options)
                state.loadIndexes(session)
            }
        }
        .confirmationDialog("Drop this index?", isPresented: Binding(get: { dropping != nil }, set: { if !$0 { dropping = nil } })) {
            Button("Drop “\(dropping?.name ?? "")”", role: .destructive) {
                guard let name = dropping?.name else { return }
                let (database, collection) = (state.database, state.collection)
                state.run { state in
                    try await session.dropIndex(database, collection, name: name)
                    state.loadIndexes(session)
                }
            }
        } message: {
            Text("Queries that use it get slower until it is built again.")
        }
    }

    private func properties(_ index: MongoSession.Index) -> String {
        var parts: [String] = []
        if index.unique { parts.append(String(localized: "unique")) }
        if index.sparse { parts.append(String(localized: "sparse")) }
        if index.hidden { parts.append(String(localized: "hidden")) }
        if let ttl = index.expireAfterSeconds { parts.append("TTL \(Int(ttl)) s") }
        if let partial = index.partial { parts.append(String(localized: "partial \(partial)")) }
        return parts.joined(separator: " · ")
    }
}

private struct MongoIndexEditor: View {
    let create: (String, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var keys = "{ field: 1 }"
    @State private var options = ""
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        Form {
            Section {
                TextField("Keys", text: $keys, prompt: Text(verbatim: "{ field: 1, other: -1 }"))
                TextField("Options", text: $options, prompt: Text(verbatim: "{ unique: true, name: 'by_field' }"))
            } footer: {
                if let error {
                    Text(verbatim: error).foregroundStyle(StudioColor.failure)
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Index") {
                    isSaving = true
                    Task {
                        do {
                            try await create(keys, options)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                        isSaving = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 240)
    }
}

// MARK: Explain

private struct MongoExplainView: View {
    @Bindable var state: MongoCollectionState
    let session: MongoSession

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("The Documents query: \(state.query.filter.isEmpty ? "{}" : state.query.filter)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Explain") { state.explain(session) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                MongoProblem(text: error)
            } else if state.isRunning {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let plan = state.explained {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let stats = plan.executionStats {
                            HStack(spacing: 16) {
                                stat("Returned", stats.nReturned)
                                stat("Keys examined", stats.totalKeysExamined)
                                stat("Documents examined", stats.totalDocsExamined)
                                stat("Time, ms", stats.executionTimeMillis)
                            }
                        }
                        ForEach(plan.insights, id: \.self) { insight in
                            Label(insight, systemImage: "lightbulb").font(.caption)
                        }
                        ForEach(plan.tree) { node in MongoPlanNode(node: node) }
                        DisclosureGroup("Raw Plan") {
                            Text(verbatim: plan.rawText)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(12)
                }
            } else {
                note("Explain shows how the server runs the Documents query: the plan, the indexes it uses, what it reads.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func stat(_ title: LocalizedStringKey, _ value: Int?) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value.map(String.init) ?? "—").font(.title3.monospacedDigit())
        }
    }
}

private struct MongoPlanNode: View {
    let node: MongoSession.Explain.Node

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: node.stage).font(.system(size: 12, design: .monospaced)).bold()
                    .foregroundStyle(node.stage == "COLLSCAN" ? StudioColor.failure : .primary)
                Text(verbatim: node.description).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(node.details.sorted { $0.key < $1.key }, id: \.key) { key, value in
                Text(verbatim: "\(key): \(value)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            ForEach(node.children) { child in
                MongoPlanNode(node: child).padding(.leading, 16)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
    }
}
