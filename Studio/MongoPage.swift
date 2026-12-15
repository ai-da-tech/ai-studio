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
    /// The databases folded away under the connection's header — until the user opens it — kept between launches.
    var isCollapsed: Bool {
        get { !NavigatorFolding.shared.isOpen("db", connection.name) }
        set { NavigatorFolding.shared.set("db", connection.name, open: !newValue) }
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
        // Opened by hand before folding was kept for every connection: it stays open.
        let old = "MongoCollapsed." + connection.name
        if let collapsed = UserDefaults.standard.object(forKey: old) as? Bool {
            if !collapsed { NavigatorFolding.shared.set("db", connection.name, open: true) }
            UserDefaults.standard.removeObject(forKey: old)
        }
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
                ReadOnlyBadge(help: "The project's MongoDB server is set read-only, so nothing is changed here either.")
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
