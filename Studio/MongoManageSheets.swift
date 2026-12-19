import Databases
import StudioArt
import SwiftUI

/// What a MongoDB's sidebar asks for in a sheet: a database, collection or view made; a collection renamed, copied
/// or dropped; a database dropped or its numbers shown.
enum MongoManaging: Hashable, Identifiable {
    case newDatabase
    case newCollection(database: String)
    case newView(database: String)
    case rename(database: String, collection: String)
    case duplicate(database: String, collection: String)
    case dropCollection(database: String, collection: String)
    case dropDatabase(database: String)
    case databaseStats(database: String)

    var id: Self { self }
}

/// The sheet for one of them, on `browser`'s connection; `open` shows a collection made, `dropped` hears of a
/// database or collection gone, so a page showing it can go.
struct MongoManageSheet: View {
    let browser: MongoBrowser
    let what: MongoManaging
    let open: (DatabaseItem) -> Void
    let dropped: (_ database: String, _ collection: String?) -> Void
    let close: () -> Void

    var body: some View {
        if let session = browser.session {
            switch what {
            case .newDatabase:
                MongoCreateCollectionForm(browser: browser, session: session, database: nil, open: open, close: close)
            case .newCollection(let database):
                MongoCreateCollectionForm(browser: browser, session: session, database: database, open: open, close: close)
            case .newView(let database):
                MongoCreateViewForm(browser: browser, session: session, database: database, open: open, close: close)
            case .rename(let database, let collection):
                MongoNameForm(browser: browser, session: session, database: database, collection: collection, copying: false, open: open, close: close)
            case .duplicate(let database, let collection):
                MongoNameForm(browser: browser, session: session, database: database, collection: collection, copying: true, open: open, close: close)
            case .dropCollection(let database, let collection):
                MongoDropForm(browser: browser, session: session, database: database, collection: collection, dropped: dropped, close: close)
            case .dropDatabase(let database):
                MongoDropForm(browser: browser, session: session, database: database, collection: nil, dropped: dropped, close: close)
            case .databaseStats(let database):
                MongoDatabaseStatsView(session: session, database: database, close: close)
            }
        } else {
            ProgressView().frame(width: 420, height: 200)
        }
    }
}

/// The bar under a sheet: what went wrong, then its buttons.
struct MongoSheetFooter<Buttons: View>: View {
    let problem: String?
    let working: Bool
    /// Why the main button waits, said quietly.
    var waiting: String? = nil
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(spacing: 8) {
                if let problem {
                    Label { Text(verbatim: problem).lineLimit(3).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .foregroundStyle(StudioColor.failure)
                } else if let waiting {
                    Text(verbatim: waiting).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                buttons()
            }
            .controlSize(.small)
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

// MARK: Making

/// Create Database (its first collection with it) and Create Collection: a plain, capped, time series or clustered one.
private struct MongoCreateCollectionForm: View {
    let browser: MongoBrowser
    let session: MongoSession
    /// The database the collection goes into; nil makes a database.
    let database: String?
    let open: (DatabaseItem) -> Void
    let close: () -> Void

    @State private var databaseName = ""
    @State private var name = ""
    @State private var options = MongoSession.CollectionOptions()
    @State private var cappedMegabytes = 1
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if database == nil {
                        TextField("Database", text: $databaseName)
                    }
                    TextField(database == nil ? "First Collection" : "Name", text: $name)
                    Picker("Kind", selection: $options.kind) {
                        Text("Collection").tag(MongoSession.CollectionOptions.Kind.plain)
                        Text("Capped").tag(MongoSession.CollectionOptions.Kind.capped)
                        Text("Time Series").tag(MongoSession.CollectionOptions.Kind.timeSeries)
                        Text("Clustered").tag(MongoSession.CollectionOptions.Kind.clustered)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    if let database {
                        Text("New Collection in \(database)").font(.headline)
                    } else {
                        Text("New Database").font(.headline)
                    }
                } footer: {
                    if database == nil {
                        Text("MongoDB makes a database with its first collection.")
                    }
                }
                switch options.kind {
                case .plain:
                    EmptyView()
                case .capped:
                    Section {
                        Stepper(value: $cappedMegabytes, in: 1...1_000_000) {
                            LabeledContent("Size") { Text("\(cappedMegabytes) MB") }
                        }
                        TextField("At Most", value: Binding(get: { options.cappedMax > 0 ? options.cappedMax : nil }, set: { options.cappedMax = max(0, $0 ?? 0) }),
                                  format: .number, prompt: Text("Any number of documents"))
                    } footer: {
                        Text("A fixed size: once full, the oldest documents make room for new ones, in the order they came.")
                    }
                case .timeSeries:
                    Section {
                        TextField("Time Field", text: $options.timeField)
                        TextField("Series Field", text: $options.metaField, prompt: Text("Optional: what names each series, e.g. sensor"))
                        Picker("Measurements", selection: $options.granularity) {
                            Text("Seconds apart").tag("seconds")
                            Text("Minutes apart").tag("minutes")
                            Text("Hours apart").tag("hours")
                        }
                        expiry
                    } footer: {
                        Text("Measurements over time, stored together by series and time. Each document needs the time field, a date.")
                    }
                case .clustered:
                    Section {
                        expiry
                    } footer: {
                        Text("Documents stored in _id order, without a separate _id index: quick to read by _id or a range of them.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(working)
            MongoSheetFooter(problem: problem, working: working, waiting: name.isEmpty && databaseName.isEmpty ? nil : blocker) {
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || blocker != nil)
            }
        }
        .frame(width: 520, height: options.kind == .plain ? (database == nil ? 250 : 210) : 440)
        .animation(.snappy, value: options.kind)
    }

    private var expiry: some View {
        TextField("Remove After", value: Binding(get: { options.expireAfterSeconds > 0 ? options.expireAfterSeconds : nil },
                                                 set: { options.expireAfterSeconds = max(0, $0 ?? 0) }),
                  format: .number, prompt: Text("Seconds; empty: kept"))
    }

    private var targetDatabase: String { (database ?? databaseName).trimmingCharacters(in: .whitespaces) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    private var blocker: String? {
        if database == nil, let problem = MongoSession.problem(withDatabaseName: targetDatabase) { return problem }
        if let problem = MongoSession.problem(withCollectionName: trimmedName) { return problem }
        if database == nil, browser.databases.contains(where: { $0.name == targetDatabase }) { return String(localized: "There is a database \(targetDatabase) already.") }
        if options.kind == .timeSeries, options.timeField.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Name the time field.") }
        return nil
    }

    private func create() {
        var options = options
        options.cappedSize = cappedMegabytes * 1_048_576
        let database = targetDatabase
        let name = trimmedName
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                try await session.createCollection(database, name, options: options)
                await browser.refresh(database)
                browser.expanded.insert(database)
                open(.mongo(connection: browser.name, database: database, collection: name))
                close()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Create View: a collection's documents through a pipeline, read like a collection.
private struct MongoCreateViewForm: View {
    let browser: MongoBrowser
    let session: MongoSession
    let database: String
    let open: (DatabaseItem) -> Void
    let close: () -> Void

    @State private var name = ""
    @State private var source = ""
    @State private var pipeline = "[\n  { $match: {} }\n]"
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name)
                    Picker("Source", selection: $source) {
                        ForEach(browser.collections[database] ?? [], id: \.name) { Text(verbatim: $0.name).tag($0.name) }
                    }
                } header: {
                    Text("New View in \(database)").font(.headline)
                }
                Section {
                    MongoPipelineEditor(text: $pipeline)
                        .frame(minHeight: 150)
                } header: {
                    Text("Pipeline")
                } footer: {
                    Text("Stages as in mongosh. The view keeps no documents: each read runs the pipeline on the source.")
                }
            }
            .formStyle(.grouped)
            .disabled(working)
            MongoSheetFooter(problem: problem, working: working) {
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || MongoSession.problem(withCollectionName: name.trimmingCharacters(in: .whitespaces)) != nil || source.isEmpty)
            }
        }
        .frame(width: 560, height: 480)
        .task {
            await browser.loadCollections(of: database)
            if source.isEmpty { source = browser.collections[database]?.first { $0.type != "view" }?.name ?? browser.collections[database]?.first?.name ?? "" }
        }
    }

    private func create() {
        let name = name.trimmingCharacters(in: .whitespaces)
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                try await session.createView(database, name, source: source, pipeline: pipeline)
                await browser.refresh(database)
                open(.mongo(connection: browser.name, database: database, collection: name))
                close()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: Renaming, copying, dropping

/// Rename and Duplicate: a new name in the same database. A copy has the documents and the indexes.
private struct MongoNameForm: View {
    let browser: MongoBrowser
    let session: MongoSession
    let database: String
    let collection: String
    let copying: Bool
    let open: (DatabaseItem) -> Void
    let close: () -> Void

    @State private var name = ""
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("New Name", text: $name)
                } header: {
                    (copying ? Text("Duplicate \(database).\(collection)") : Text("Rename \(database).\(collection)")).font(.headline)
                } footer: {
                    copying ? Text("The server copies the documents, then the indexes are made on the copy. A large collection takes a while.")
                        : Text("Pages and scripts that use the old name stop finding it.")
                }
            }
            .formStyle(.grouped)
            .disabled(working)
            MongoSheetFooter(problem: problem, working: working) {
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button(copying ? "Duplicate" : "Rename") { run() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || blocker != nil)
            }
        }
        .frame(width: 460, height: 220)
        .onAppear { name = copying ? "\(collection)_copy" : collection }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    private var blocker: String? {
        if let problem = MongoSession.problem(withCollectionName: trimmed) { return problem }
        if trimmed == collection || (browser.collections[database] ?? []).contains(where: { $0.name == trimmed }) {
            return String(localized: "There is a collection \(trimmed) already.")
        }
        return nil
    }

    private func run() {
        let name = trimmed
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                if copying {
                    _ = try await session.duplicateCollection(database, from: collection, to: name)
                } else {
                    try await session.renameCollection(database, from: collection, to: name)
                }
                await browser.refresh(database)
                open(.mongo(connection: browser.name, database: database, collection: name))
                close()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Drop a collection or a whole database, once its name is typed.
private struct MongoDropForm: View {
    let browser: MongoBrowser
    let session: MongoSession
    let database: String
    /// The collection; nil drops the database.
    let collection: String?
    let dropped: (_ database: String, _ collection: String?) -> Void
    let close: () -> Void

    @State private var typed = ""
    @State private var problem: String?
    @State private var working = false

    private var name: String { collection ?? database }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $typed, prompt: Text(verbatim: name))
                } header: {
                    (collection == nil ? Text("Drop the database \(database)?") : Text("Drop \(database).\(name)?")).font(.headline)
                } footer: {
                    (collection == nil ? Text("Every collection in it goes, with its documents and indexes; it can’t be brought back. Type its name to drop it.")
                        : Text("Its documents and indexes go; it can’t be brought back. Type its name to drop it."))
                }
            }
            .formStyle(.grouped)
            .disabled(working)
            MongoSheetFooter(problem: problem, working: working) {
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Drop", role: .destructive) { drop() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || typed != name)
            }
        }
        .frame(width: 460, height: 230)
    }

    private func drop() {
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                if let collection {
                    try await session.dropCollection(database, collection)
                    await browser.refresh(database)
                } else {
                    try await session.dropDatabase(database)
                    browser.expanded.remove(database)
                    await browser.refresh(nil)
                }
                dropped(database, collection)
                close()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: Numbers

private func bytes(_ value: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
}

/// Database Stats: collections, documents, sizes and the disk it is on.
private struct MongoDatabaseStatsView: View {
    let session: MongoSession
    let database: String
    let close: () -> Void

    @State private var stats: MongoSession.DatabaseStats?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let stats {
                        LabeledContent("Collections", value: stats.collections.formatted())
                        if stats.views > 0 { LabeledContent("Views", value: stats.views.formatted()) }
                        LabeledContent("Documents", value: stats.documents.formatted())
                        if let average = stats.averageDocument { LabeledContent("Average Document", value: bytes(average)) }
                    } else if problem == nil {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } header: {
                    Text("\(database)").font(.headline)
                }
                if let stats {
                    Section("Size") {
                        LabeledContent("Data", value: bytes(stats.dataSize))
                        LabeledContent("On Disk", value: bytes(stats.storageSize))
                        LabeledContent("Indexes", value: "\(stats.indexes.formatted()) · \(bytes(stats.indexSize))")
                        if let used = stats.diskUsed, let total = stats.diskTotal, total > 0 {
                            LabeledContent("Disk") {
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text("\(bytes(used)) of \(bytes(total))")
                                    ProgressView(value: min(used / total, 1)).frame(width: 160)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            MongoSheetFooter(problem: problem, working: false) {
                Button("Done", action: close).buttonStyle(.glass).keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 440, height: 420)
        .task {
            do { stats = try await session.databaseStats(database) } catch { problem = error.localizedDescription }
        }
    }
}

/// A collection's Stats tab: its numbers, its indexes' sizes and how it was made.
struct MongoStatsView: View {
    let state: MongoCollectionState
    let session: MongoSession

    @State private var stats: MongoSession.CollectionStats?
    @State private var problem: String?
    @State private var reads = 0

    var body: some View {
        Form {
            if let stats {
                if stats.type == "view" {
                    Section("View") {
                        LabeledContent("Source", value: stats.viewOn ?? "")
                        if let pipeline = stats.pipeline {
                            Text(verbatim: pipeline).font(.code()).textSelection(.enabled)
                        }
                    }
                } else {
                    Section("Documents") {
                        LabeledContent("Documents", value: stats.documents.formatted())
                        if let average = stats.averageDocument { LabeledContent("Average Document", value: bytes(average)) }
                        LabeledContent("Data", value: bytes(stats.dataSize))
                        LabeledContent("On Disk", value: bytes(stats.storageSize))
                        if stats.freeStorage > 0 { LabeledContent("Free for Reuse", value: bytes(stats.freeStorage)) }
                        if stats.shards > 1 { LabeledContent("Shards", value: stats.shards.formatted()) }
                    }
                    Section {
                        ForEach(stats.indexes, id: \.name) { index in
                            LabeledContent(index.name, value: bytes(index.size))
                        }
                    } header: {
                        Text("Indexes · \(bytes(stats.indexSize))")
                    }
                    Section("Made As") {
                        LabeledContent("Kind", value: kind(stats))
                        if stats.capped {
                            if let size = stats.cappedSize { LabeledContent("Size", value: bytes(size)) }
                            if let most = stats.cappedMax { LabeledContent("At Most", value: most.formatted()) }
                        }
                        if let field = stats.timeField { LabeledContent("Time Field", value: field) }
                        if let field = stats.metaField { LabeledContent("Series Field", value: field) }
                        if let granularity = stats.granularity { LabeledContent("Measurements", value: granularity) }
                        if let seconds = stats.expireAfterSeconds {
                            LabeledContent("Removed After", value: Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated)))
                        }
                        LabeledContent("Validation", value: stats.validated ? String(localized: "Rules set") : String(localized: "None"))
                    }
                }
            } else if let problem {
                Text(verbatim: problem).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .overlay(alignment: .topTrailing) {
            Button { reads += 1 } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Read again")
                .padding(10)
        }
        .task(id: reads) {
            do {
                stats = try await session.collectionStats(state.database, state.collection)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func kind(_ stats: MongoSession.CollectionStats) -> String {
        if stats.type == "timeseries" { return String(localized: "Time series") }
        if stats.capped { return String(localized: "Capped") }
        if stats.clustered { return String(localized: "Clustered") }
        return String(localized: "Collection")
    }
}

/// A sheet asked for on one MongoDB connection.
@MainActor
struct MongoManagingSheet: Identifiable {
    let browser: MongoBrowser
    let what: MongoManaging
    let id: String

    init(browser: MongoBrowser, what: MongoManaging) {
        self.browser = browser
        self.what = what
        id = "\(browser.name)/\(what)"
    }
}
