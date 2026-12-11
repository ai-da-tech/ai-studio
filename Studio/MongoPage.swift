import AppKit
import CodeEditing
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
    /// The Overview page's last reads and charts.
    let server = DatabaseOverviewState()
    /// A dump or a restore running, shown in a sheet with its output.
    var job: TerminalSession?
    /// What an import came to, or why a tool couldn't start.
    var message: String?
    /// A sheet making, renaming, copying or dropping a database or collection, or a database's numbers.
    var managing: MongoManaging?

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
            databases = Self.ordered(try await session.databases())
            state = .connected(server)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The server's own databases last.
    static let systemDatabases: Set = ["admin", "config", "local"]

    private static func ordered(_ found: [MongoSession.Database]) -> [MongoSession.Database] {
        found.filter { !systemDatabases.contains($0.name) } + found.filter { systemDatabases.contains($0.name) }
    }

    /// Reads the databases again after one was made or dropped, and `database`'s collections after a change in it.
    func refresh(_ database: String?) async {
        guard let session else { return }
        if let found = try? await session.databases() { databases = Self.ordered(found) }
        if let database {
            collections[database] = databases.contains { $0.name == database } ? (try? await session.collections(in: database)) ?? [] : nil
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
        state.connection = connection.name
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
    enum Section: String, CaseIterable { case documents, aggregations, schema, validation, indexes, explain, stats }
    enum Look: String { case list, table, json }

    let database: String
    let collection: String
    /// The connection's name, for the query history.
    var connection = ""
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
    private(set) var indexUsageError: String?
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
    /// Each section's own failure and run: one section's error doesn't show on another, and going to another
    /// section doesn't stop what this one is reading.
    private(set) var errors: [Section: String] = [:]
    private var runs: [Section: Task<Void, Never>] = [:]
    private var runIDs: [Section: UUID] = [:]
    /// The Explain section explains the pipeline instead of the Documents query.
    var explainsPipeline = false

    init(database: String, collection: String) {
        self.database = database
        self.collection = collection
    }

    var namespace: String { "\(database).\(collection)" }

    var error: String? { errors[section] }
    var isRunning: Bool { runs[section] != nil }

    /// Runs `work` for the section shown now (or `section`); its failure shows there. A new run stops the one before.
    func run(in section: Section? = nil, _ work: @escaping @MainActor (MongoCollectionState) async throws -> Void) {
        let section = section ?? self.section
        runs[section]?.cancel()
        errors[section] = nil
        let id = UUID()
        runIDs[section] = id
        runs[section] = Task {
            do {
                try await work(self)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.errors[section] = error.localizedDescription }
            }
            if !Task.isCancelled, self.runIDs[section] == id { self.runs[section] = nil }
        }
    }

    func cancel() {
        runs[section]?.cancel()
        runs[section] = nil
    }

    func find(_ session: MongoSession) {
        let (database, collection, query) = (database, collection, query)
        run(in: .documents) { state in
            let found = try await session.find(database, collection, query)
            state.found = found
            var record = MongoQueryRecord(find: query, connection: state.connection, database: database, collection: collection)
            (record.count, record.elapsedMS) = (found.count, found.elapsedMS)
            MongoQueries.shared.change { $0.remember(record) }
        }
    }

    /// A query or pipeline from the history goes back where it was written; a query is found again.
    func apply(_ record: MongoQueryRecord, _ session: MongoSession) {
        switch record.kind {
        case .find:
            query = record.query(keeping: query)
            if !query.project.isEmpty || !query.sort.isEmpty || !query.collation.isEmpty { showsOptions = true }
            find(session)
        case .aggregate:
            pipeline = record.pipeline
            if stages != nil { showStages(true) }
        }
    }

    func page(_ skip: Int, _ session: MongoSession) {
        query.skip = max(0, skip)
        find(session)
    }

    func aggregate(_ session: MongoSession) {
        let (database, collection, pipeline, limit, maxTime) = (database, collection, pipeline, query.limit, query.maxTimeMS)
        run(in: .aggregations) { state in
            let found = try await session.aggregate(database, collection, pipeline: pipeline, limit: limit, maxTimeMS: maxTime)
            state.aggregated = found
            var record = MongoQueryRecord(pipeline: pipeline, connection: state.connection, database: database, collection: collection)
            (record.count, record.elapsedMS) = (found.documents.count, found.elapsedMS)
            MongoQueries.shared.change { $0.remember(record) }
        }
    }

    func analyze(_ session: MongoSession) {
        let (database, collection, filter, sample) = (database, collection, query.filter, schemaSample)
        run(in: .schema) { state in state.schema = try await session.schema(database, collection, filter: filter, sampleSize: sample) }
    }

    func loadIndexes(_ session: MongoSession) {
        let (database, collection) = (database, collection)
        run(in: .indexes) { state in
            let list = try await session.indexList(database, collection)
            state.indexes = list.indexes
            state.indexUsageError = list.usageError
        }
    }

    func explain(_ session: MongoSession) {
        let (database, collection, query, pipeline, explainsPipeline) = (database, collection, query, pipeline, explainsPipeline)
        run(in: .explain) { state in
            state.explained = explainsPipeline ? try await session.explain(database, collection, pipeline: pipeline)
                                               : try await session.explain(database, collection, query)
        }
    }

    /// Whether the plan's sheet is open, over Documents or Aggregations.
    var explainShown = false
    var explainError: String? { errors[.explain] }
    var isExplaining: Bool { runs[.explain] != nil }

    /// From Documents: the filter's plan, in a sheet over the page.
    func explainQuery(_ session: MongoSession) {
        explainsPipeline = false
        explainShown = true
        explain(session)
    }

    /// From Aggregations: the pipeline's plan, in a sheet over the page.
    func explainPipeline(_ session: MongoSession) {
        explainsPipeline = true
        explainShown = true
        explain(session)
    }

    func show(_ message: String) { errors[section] = message }

    /// Another target in Explain: its last plan was for the other one.
    func clearExplained() {
        explained = nil
        errors[.explain] = nil
    }

    // MARK: Validation

    func loadValidation(_ session: MongoSession) {
        let (database, collection) = (database, collection)
        run(in: .validation) { state in
            let loaded = try await session.validation(database, collection)
            state.savedValidation = loaded
            state.validation = loaded
            state.failing = nil
        }
    }

    /// Rules written from a sample's schema, into the editor; nothing is saved yet.
    func generateValidation(_ session: MongoSession) {
        let (database, collection, sample) = (database, collection, schemaSample)
        run(in: .validation) { state in
            let schema = try await session.schema(database, collection, filter: "", sampleSize: sample)
            state.validation.validator = MongoSession.validator(from: schema)
            state.failing = nil
        }
    }

    func countFailing(_ session: MongoSession) {
        let (database, collection, validator) = (database, collection, validation.validator)
        run(in: .validation) { state in state.failing = try await session.failingValidation(database, collection, validator: validator) }
    }

    func saveValidation(_ session: MongoSession) {
        let (database, collection, validation) = (database, collection, validation)
        run(in: .validation) { state in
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
                // Explain opens as a sheet from Documents and Aggregations; the section stays only as its runs' key.
                case .explain: MongoDocumentsView(browser: browser, state: state, session: session)
                case .stats: MongoStatsView(state: state, session: session)
                }
            }
            .sheet(isPresented: $state.explainShown) {
                MongoExplainView(state: state, session: session) { state.explainShown = false }
            }
            #if DEBUG
            // `-StudioMongoExplain query|pipeline` explains that at once, for screenshots.
            .task {
                guard let wanted = UserDefaults.standard.string(forKey: "StudioMongoExplain"), state.explained == nil else { return }
                if wanted == "pipeline" { state.explainPipeline(session) } else { state.explainQuery(session) }
            }
            #endif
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
        // The Git bar's size: one size for a page's top line across the app.
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var title: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.doc").foregroundStyle(.secondary)
            Text(verbatim: state.namespace).font(.callout.weight(.semibold)).textSelection(.enabled)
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
            Text("Stats").tag(MongoCollectionState.Section.stats)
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
        // Not VSplitView: in this page it took more width than the page had and showed its left part off the edge —
        // the pipeline's text with it, so the box looked empty (2026-12-11).
        RememberedSplit(storageKey: "MongoPipelineResultsShare", minLeading: 140, minTrailing: 160, defaultFraction: 0.6, vertical: true) {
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
                            .lineLimit(1)
                            .layoutPriority(-1)
                    }
                    Spacer(minLength: 0)
                    MongoQueryHistoryButton(kind: .aggregate, connection: state.connection, database: state.database, collection: state.collection,
                                            current: { MongoQueryRecord(pipeline: state.pipeline, connection: state.connection, database: state.database, collection: state.collection) },
                                            apply: { state.apply($0, session) })
                    MongoExportMenu(state: state, pipeline: true, session: session, uri: browser.connection.uri)
                    Button("Explain") { state.explainPipeline(session) }
                        .help("How the server runs this pipeline: each stage, the indexes, what each shard reads")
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
                    MongoPipelineEditor(text: $state.pipeline, fields: { [state] in state.completionFields }, focused: true)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioColor.hairline))
                        // An empty pipeline shows what one looks like, so the box reads as the place to write.
                        .overlay(alignment: .topLeading) {
                            if state.pipeline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(verbatim: "[\n  { $match: { status: \"A\" } },\n  { $group: { _id: \"$customer\", total: { $sum: \"$amount\" } } }\n]")
                                    .font(.code())
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 10)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel("Pipeline")
                }
            }
            .padding(12)
            // A split view's pane takes what its content asks for: unclamped, the header's width pushed the whole
            // pane — the pipeline's text with it — off the page's left edge, and the box looked empty (2026-12-11).
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 140, idealHeight: 220, alignment: .leading)
        } trailing: {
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
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 160)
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
    /// For the code: the password is left out.
    let uri: String
    @State private var code: MongoCodeExport.Source?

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
                    Divider()
                    Button("Export to Language…") { code = pipeline ? .pipeline(state.pipeline) : .find(state.query) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(pipeline ? Text("Write all the pipeline's results into a file, or the pipeline as code") : Text("Write all the documents the filter finds into a file, with Project and Sort, or the query as code"))
            }
        }
        #if DEBUG
        // `-StudioMongoCode go` opens Export to Language in that language, for screenshots.
        .task {
            guard let wanted = UserDefaults.standard.string(forKey: "StudioMongoCode"), state.section == (pipeline ? .aggregations : .documents) else { return }
            UserDefaults.standard.set(wanted, forKey: "MongoExportLanguage")
            try? await Task.sleep(for: .seconds(3))
            code = pipeline ? .pipeline(state.pipeline) : .find(state.query)
        }
        #endif
        .sheet(isPresented: Binding(get: { code != nil }, set: { if !$0 { code = nil } })) {
            if let code {
                MongoCodeSheet(source: code, database: state.database, collection: state.collection, uri: uri) { self.code = nil }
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
                    MongoCodeText(text: preview.documents.map(\.shell).joined(separator: "\n"), delta: -1)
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
    /// The editor opened on a collection without rules ("Write Rules").
    @State private var writes = false

    private var readOnly: Bool { browser.connection.readOnly }
    private var hasRules: Bool { !state.validation.validator.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if state.savedValidation == nil {
                if let error = state.error { MongoProblem(text: error) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else if !hasRules, !writes {
                empty
            } else {
                toolbar
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // Not VSplitView: it can take more width than the page has and show its left part off the edge.
                RememberedSplit(storageKey: "MongoValidationEditorShare", minLeading: 90, minTrailing: 120, defaultFraction: 0.6, vertical: true) {
                    rules
                } trailing: {
                    editor
                }
                status
            }
        }
        .task { if state.savedValidation == nil { state.loadValidation(session) } }
        .confirmationDialog("Set these validation rules?", isPresented: $asksToSave) {
            Button("Save on “\(state.namespace)”") { state.saveValidation(session) }
        } message: {
            Text("From now on inserts and updates of \(state.namespace) are checked against them.")
        }
    }

    /// No rules yet: what they are for, and the two ways to start.
    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.shield").font(.system(size: 30)).foregroundStyle(.secondary)
            Text("No validation rules").font(.headline)
            Text("Any document goes into \(state.namespace). Rules check inserts and updates: the fields a document must have and their types. Generate them from a sample of the documents, or write them.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack {
                Button("Generate from Schema") { writes = true; state.generateValidation(session) }
                    .buttonStyle(.borderedProminent)
                    .help("Write $jsonSchema rules from a sample of the documents: their fields, types and the fields all of them have")
                Button("Write Rules") { writes = true; state.validation.validator = "{\n  $jsonSchema: {\n    bsonType: 'object',\n    required: [],\n    properties: {}\n  }\n}" }
                    .disabled(readOnly)
            }
            if readOnly {
                Text("This connection is read-only: rules can be generated and checked against the documents, not saved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = state.error { Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled) }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("Level", selection: $state.validation.level) {
                Text(verbatim: "strict").tag("strict")
                Text(verbatim: "moderate").tag("moderate")
                Text(verbatim: "off").tag("off")
            }
            .fixedSize()
            .help("strict checks every insert and update; moderate leaves documents that already broke the rules alone")
            .disabled(readOnly)
            Picker("Action", selection: $state.validation.action) {
                Text(verbatim: "error").tag("error")
                Text(verbatim: "warn").tag("warn")
            }
            .fixedSize()
            .help("error turns a write away; warn lets it in and logs it")
            .disabled(readOnly)
            Spacer()
            Button("Generate from Schema") { state.generateValidation(session) }
                .help("Write $jsonSchema rules from a sample of the documents: their fields, types and the fields all of them have")
            Button("Check Documents") { state.countFailing(session) }
                .help("Count the documents these rules would turn away")
            Button("Revert") { writes = false; state.loadValidation(session) }
                .disabled(state.savedValidation == state.validation)
            if !readOnly {
                Button("Save") { asksToSave = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.savedValidation == state.validation)
                    .help("Set these rules on the collection")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The `$jsonSchema`'s rules field by field, read from the text as it is edited.
    @ViewBuilder private var rules: some View {
        let parsed = MongoSession.rules(of: state.validation.validator)
        if let parsed, !parsed.rules.isEmpty {
            VStack(spacing: 0) {
                Table(parsed.rules) {
                    TableColumn("Field") { rule in
                        Text(verbatim: rule.path).font(.code())
                    }
                    .width(min: 140, ideal: 220)
                    TableColumn("Type") { rule in
                        Text(verbatim: rule.types.isEmpty ? "—" : rule.types).foregroundStyle(rule.types.isEmpty ? .tertiary : .primary)
                    }
                    .width(min: 80, ideal: 130)
                    TableColumn("Required") { rule in
                        if rule.required { MongoBadge(text: String(localized: "required")) }
                    }
                    .width(80)
                    TableColumn("Rule") { rule in
                        Text(verbatim: rule.details.joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(2).help(Text(verbatim: rule.details.joined(separator: "\n")))
                    }
                }
                .alternatingRowBackgrounds(.disabled)
                if parsed.hasExpression {
                    Text("Besides these fields the rules check a query expression: see the text below.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
            }
        } else {
            note(parsed == nil ? "The rules can't be read as a document yet." : "The rules are a query expression, without $jsonSchema fields: see the text below.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var editor: some View {
        if readOnly {
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: state.validation.validator)
                    .font(.code())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .background(.quaternary.opacity(0.2))
            .accessibilityLabel("Validator")
        } else {
            MongoPipelineEditor(text: $state.validation.validator, kind: .filter, fields: { [state] in state.completionFields })
                .padding(8)
                .background(.quaternary.opacity(0.2))
                .accessibilityLabel("Validator")
        }
    }

    private var status: some View {
        HStack {
            if let error = state.error {
                Text(verbatim: error).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            } else if state.isRunning {
                ProgressView().controlSize(.small)
            } else if let failing = state.failing {
                Text(failing == 0 ? String(localized: "Every document passes these rules.") : String(localized: "\(failing) documents don't pass these rules."))
                    .foregroundStyle(failing == 0 ? Color.secondary : StudioColor.waiting)
            }
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// A short capsule label: an index's type and properties, a rule's "required".
struct MongoBadge: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: Schema

private struct MongoSchemaView: View {
    @Bindable var state: MongoCollectionState
    let session: MongoSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Sample").foregroundStyle(.secondary)
                Picker("Sample", selection: $state.schemaSample) {
                    ForEach([100, 1_000, 5_000, 10_000], id: \.self) { Text(verbatim: $0.formatted()).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                if !state.query.filter.isEmpty {
                    Text("of documents matching \(state.query.filter)").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let schema = state.schema, !state.isRunning { summary(schema) }
                Button("Analyze") { state.analyze(session) }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isRunning)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                MongoProblem(text: error)
            } else if state.isRunning {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Sampling \(state.schemaSample) documents…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let schema = state.schema {
                if schema.fields.isEmpty {
                    note("No fields in the sample: the collection is empty, or no document matches the filter.").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        if !schema.suggestions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(schema.suggestions, id: \.self) { Label($0, systemImage: "lightbulb").font(.caption) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        }
                        Table(rows(schema.fields, depth: 0)) {
                            TableColumn("Field") { row in
                                Text(verbatim: row.depth == 0 ? row.field.path : "↳ " + (row.field.path.split(separator: ".").last.map(String.init) ?? row.field.path))
                                    .font(.system(size: 12, weight: row.depth == 0 ? .medium : .regular, design: .monospaced))
                                    .padding(.leading, CGFloat(row.depth) * 14)
                                    .help(Text(verbatim: row.field.path))
                            }
                            .width(min: 160, ideal: 260)
                            TableColumn("Presence") { row in presence(row.field.probability) }
                                .width(min: 90, ideal: 120)
                            TableColumn("Types") { row in types(row.field) }
                                .width(min: 140, ideal: 220)
                            TableColumn("Statistics") { row in
                                Text(verbatim: statistics(row.field)).foregroundStyle(.secondary).lineLimit(2)
                                    .help(Text(verbatim: statistics(row.field)))
                            }
                        }
                        .alternatingRowBackgrounds(.disabled)
                    }
                }
            } else {
                note("Analyze a sample of the collection to see its fields and their types.").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The schema is what one opens this section for: sampled right away the first time.
        .task { if state.schema == nil, !state.isRunning, state.error == nil { state.analyze(session) } }
    }

    struct Row: Identifiable {
        let field: MongoSession.Schema.Field
        let depth: Int
        var id: String { field.path }
    }

    private func rows(_ fields: [MongoSession.Schema.Field], depth: Int) -> [Row] {
        fields.flatMap { field in [Row(field: field, depth: depth)] + rows(field.types.flatMap { $0.fields ?? [] }, depth: depth + 1) }
    }

    private func summary(_ schema: MongoSession.Schema) -> some View {
        let total = schema.totalDocuments.map { String(localized: "\(schema.sampledDocuments.formatted()) of \($0.formatted()) documents") }
            ?? String(localized: "\(schema.sampledDocuments.formatted()) documents")
        return Text(verbatim: [total, String(localized: "\(schema.fields.count) fields"), "\(schema.elapsedMS) ms"].joined(separator: " · "))
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    private func presence(_ probability: Double) -> some View {
        HStack(spacing: 6) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(probability >= 1 ? StudioColor.success.opacity(0.7) : Color.accentColor.opacity(0.7))
                        .frame(width: max(2, geometry.size.width * probability))
                }
            }
            .frame(height: 5)
            Text(verbatim: probability.formatted(.percent.precision(.fractionLength(0))))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    private func types(_ field: MongoSession.Schema.Field) -> some View {
        HStack(spacing: 4) {
            ForEach(field.types) { type in
                let color = MongoValueColor.of(BSONValue.Kind(rawValue: type.name) ?? .other)
                MongoBadge(text: field.types.count > 1 ? "\(type.name) \(type.probability.formatted(.percent.precision(.fractionLength(0))))" : type.name,
                           tint: color == .secondary ? .secondary : color)
            }
        }
    }

    private func statistics(_ field: MongoSession.Schema.Field) -> String {
        field.types.flatMap { type -> [String] in
            var parts: [String] = []
            if let min = type.min, let max = type.max {
                var range = "\(min) … \(max)"
                if let average = type.average { range += String(localized: ", avg \(average.formatted(.number.precision(.fractionLength(0...2))))") }
                parts.append(range)
            }
            if let minLength = type.minLength, let maxLength = type.maxLength { parts.append(String(localized: "length \(minLength)–\(maxLength)")) }
            if let unique = type.unique { parts.append(String(localized: "\(unique) unique")) }
            return parts
        }.joined(separator: " · ")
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
                if let indexes = state.indexes {
                    let total = indexes.compactMap(\.size).reduce(0, +)
                    Text(verbatim: [String(localized: "\(indexes.count) indexes"),
                                    indexes.contains { $0.size != nil } ? ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .memory) : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if state.isRunning { ProgressView().controlSize(.small) }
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
                if let usageError = state.indexUsageError {
                    Label("Usage can't be read: \(usageError)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                if indexes.isEmpty {
                    note("No indexes on this collection.").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    table(indexes)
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

    private func table(_ indexes: [MongoSession.Index]) -> some View {
        Table(indexes) {
            TableColumn("Name & Definition") { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: index.name).font(.code(weight: .medium))
                    Text(verbatim: definition(index)).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .help(Text(verbatim: index.key))
            }
            .width(min: 200, ideal: 340)
            TableColumn("Type") { index in MongoBadge(text: index.type.uppercased()) }
                .width(min: 70, ideal: 90)
            TableColumn("Size") { index in
                Text(verbatim: index.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) } ?? "—").monospacedDigit()
            }
            .width(min: 60, ideal: 80)
            TableColumn("Usage") { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: index.ops.map { Int($0).formatted() } ?? "—").monospacedDigit()
                    if let since = since(index) {
                        Text("since \(since)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help(Text("Times queries used the index since the server started counting (all shards together)"))
            }
            .width(min: 100, ideal: 140)
            TableColumn("Properties") { index in
                HStack(spacing: 4) {
                    ForEach(properties(index), id: \.self) { MongoBadge(text: $0) }
                    if properties(index).isEmpty { Text(verbatim: "—").foregroundStyle(.tertiary) }
                }
                .help(Text(verbatim: index.partial.map { String(localized: "Partial: \($0)") } ?? ""))
            }
            .width(min: 90, ideal: 160)
            TableColumn("Status") { index in
                if index.building {
                    MongoBadge(text: String(localized: "BUILDING"), tint: StudioColor.waiting)
                } else if index.hidden {
                    MongoBadge(text: String(localized: "HIDDEN"))
                } else {
                    MongoBadge(text: String(localized: "READY"), tint: StudioColor.success)
                }
            }
            .width(min: 70, ideal: 90)
            TableColumn("") { index in
                if index.name != "_id_", !browser.connection.readOnly {
                    Button { dropping = index } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Drop index")
                }
            }
            .width(30)
        }
        .alternatingRowBackgrounds(.disabled)
    }

    /// `AreaId ↑, SkuId ↑`; a text or geo field with its kind.
    private func definition(_ index: MongoSession.Index) -> String {
        index.fields.map { field in
            switch field.kind {
            case "1": "\(field.field) ↑"
            case "-1": "\(field.field) ↓"
            default: "\(field.field) (\(field.kind))"
            }
        }.joined(separator: ", ")
    }

    private func since(_ index: MongoSession.Index) -> String? {
        guard let text = index.since else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { return text }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    private func properties(_ index: MongoSession.Index) -> [String] {
        var parts: [String] = []
        if index.unique { parts.append(String(localized: "UNIQUE")) }
        if index.sparse { parts.append(String(localized: "SPARSE")) }
        if let ttl = index.expireAfterSeconds { parts.append("TTL \(Int(ttl)) s") }
        if index.partial != nil { parts.append(String(localized: "PARTIAL")) }
        if let collation = index.collation { parts.append(String(localized: "COLLATION \(collation)")) }
        return parts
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
        .font(.code())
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
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Explain").font(.headline)
                Picker("Explain", selection: $state.explainsPipeline) {
                    Text("Documents Query").tag(false)
                    Text("Pipeline").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("What to explain: the filter of Documents, or the pipeline of Aggregations")
                Text(verbatim: shown)
                    .font(.code())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(Text(verbatim: shown))
                Spacer()
                Button("Explain Again", systemImage: "arrow.clockwise") { state.explain(session) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isExplaining)
                    .help("Run it with the server's explain again (⌘↩)")
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .onChange(of: state.explainsPipeline) { state.explain(session) }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if let error = state.explainError {
                    MongoProblem(text: error)
                } else if state.isExplaining || state.explained == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let plan = state.explained {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if state.explainsPipeline, state.pipeline.contains("$out") || state.pipeline.contains("$merge") {
                                Label("A pipeline with $out or $merge is only planned, not run.", systemImage: "info.circle").font(.caption)
                            }
                            if let stats = plan.executionStats {
                                HStack(spacing: 16) {
                                    stat("Returned", stats.nReturned)
                                    stat("Keys examined", stats.totalKeysExamined)
                                    stat("Documents examined", stats.totalDocsExamined)
                                    stat("Time, ms", stats.executionTimeMillis)
                                }
                            }
                            ForEach(plan.insights, id: \.self) { insight in
                                // The hints mark their key words as Markdown, **collection scan**.
                                Label {
                                    Text((try? AttributedString(markdown: insight)) ?? AttributedString(insight))
                                } icon: {
                                    Image(systemName: "lightbulb")
                                }
                                .font(.caption)
                            }
                            ForEach(plan.tree) { node in MongoPlanNode(node: node) }
                            DisclosureGroup("Raw Plan") {
                                Text(verbatim: plan.rawText)
                                    .font(.code(-1))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 480, idealHeight: 620)
    }

    /// The query or the pipeline, on one line.
    private var shown: String {
        if state.explainsPipeline {
            return state.pipeline.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }
        return state.query.filter.isEmpty ? "{}" : state.query.filter
    }

    private func stat(_ title: LocalizedStringKey, _ value: Int?) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value.map { $0.formatted() } ?? "—").font(.title3.monospacedDigit())
        }
    }
}

private struct MongoPlanNode: View {
    let node: MongoSession.Explain.Node

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: node.stage).font(.code()).bold()
                    .foregroundStyle(node.stage == "COLLSCAN" ? StudioColor.failure : .primary)
                Text(verbatim: node.description).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(node.details.sorted { $0.key < $1.key }, id: \.key) { key, value in
                Text(verbatim: "\(key): \(value)").font(.code(-1)).foregroundStyle(.secondary)
            }
            ForEach(node.children) { child in
                MongoPlanNode(node: child).padding(.leading, 16)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
    }
}
