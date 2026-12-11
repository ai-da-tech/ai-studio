import AppKit
import Databases
import StudioArt
import SwiftUI

typealias OplogEntry = MongoSession.OplogEntry
typealias ProfiledOperation = MongoSession.ProfiledOperation

// MARK: - Oplog

/// A replica set's oplog, as the mongo-compass extension opens local.oplog.rs, read into operations: newest first,
/// narrowed to a database or a collection and to kinds of operation, batches (applyOps) unfolded, and followed as
/// new ones come. Only read.
@MainActor
@Observable
final class MongoOplogState {
    var filter = MongoSession.OplogFilter()
    var limit = 200
    var follows = false
    var picked: OplogEntry.ID?
    private(set) var entries: [OplogEntry] = []
    private(set) var window: MongoSession.OplogWindow?
    private(set) var error: String?
    private(set) var isLoading = false
    private(set) var readAt: Date?

    func load(_ session: MongoSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            entries = try await session.oplog(filter, limit: limit)
            window = try? await session.oplogWindow()
            error = nil
            readAt = .now
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Every two seconds, what came after the newest one shown.
    func follow(_ session: MongoSession) async {
        while follows, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard follows, !Task.isCancelled else { return }
            guard let newest = entries.first else {
                await load(session)
                continue
            }
            if let fresh = try? await session.oplog(filter, limit: limit, after: (newest.t, newest.i)), !fresh.isEmpty {
                entries = Array((fresh.reversed() + entries).prefix(limit))
            }
            readAt = .now
        }
    }
}

struct MongoOplogPage: View {
    let browser: MongoBrowser
    let session: MongoSession
    @State private var state = MongoOplogState()
    @State private var namespace = ""

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error, state.entries.isEmpty {
                ContentUnavailableView {
                    Label("The oplog can't be read", systemImage: "clock.badge.exclamationmark")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else {
                RememberedSplit(storageKey: "MongoOplogShare", minLeading: 420, minTrailing: 300, defaultFraction: 0.38, hidesTrailing: picked == nil) {
                    VStack(spacing: 0) {
                        table
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let picked {
                        MongoDocumentDetail(title: Text(verbatim: picked.namespace), facts: facts(picked), document: picked.raw)
                            .id(picked.id)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioMongoPick") { state.picked = state.entries.first?.id }
            #endif
        }
        .task(id: state.follows) { await state.follow(session) }
        .onChange(of: state.filter) { Task { await state.load(session) } }
        .onChange(of: state.limit) { Task { await state.load(session) } }
    }

    private var picked: OplogEntry? { state.entries.first { $0.id == state.picked } }

    private var bar: some View {
        HStack(spacing: 8) {
            if let window = state.window {
                Text(windowText(window))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(windowHelp(window))
            }
            Spacer()
            ForEach(OplogEntry.Kind.allCases, id: \.self) { kind in
                Toggle(isOn: Binding(get: { state.filter.kinds.contains(kind) }, set: { on in
                    if on { state.filter.kinds.insert(kind) } else if state.filter.kinds.count > 1 { state.filter.kinds.remove(kind) }
                })) {
                    Text(verbatim: kind.name)
                }
                .toggleStyle(.button)
                .help(kind.help)
            }
            TextField("Namespace", text: $namespace, prompt: Text(verbatim: "db or db.collection"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
                .onSubmit { state.filter.namespace = namespace }
                .help("A database or one collection; Return applies it")
            Picker("Show", selection: $state.limit) {
                ForEach([100, 200, 500, 1000], id: \.self) { Text("Last \($0)").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Toggle("Follow", isOn: $state.follows)
                .toggleStyle(.checkbox)
                .help("Add new operations at the top as they come, every 2 seconds")
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var table: some View {
        Table(state.entries, selection: $state.picked) {
            TableColumn("Time") { entry in
                Text(entry.time.formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3))))
                    .monospacedDigit()
                    .help(entry.time.formatted(date: .complete, time: .complete))
            }
            .width(min: 80, ideal: 100)
            TableColumn("Operation") { entry in
                HStack(spacing: 4) {
                    Text(verbatim: entry.kind?.name ?? entry.op).foregroundStyle(entry.kind?.color ?? .secondary)
                    if entry.batchSize > 1, let part = entry.part {
                        Text(verbatim: "\(part + 1)/\(entry.batchSize)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(entry.inTransaction ? "One of a transaction's operations" : "One of a batch written as one entry")
                    }
                }
            }
            .width(min: 100, ideal: 120)
            TableColumn("Namespace") { entry in
                Text(verbatim: entry.namespace).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 90, ideal: 160)
            TableColumn("Change") { entry in
                Text(verbatim: entry.summary)
                    .font(.code(-0.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .width(min: 120, ideal: 380)
        }
        .contextMenu(forSelectionType: OplogEntry.ID.self) { ids in
            if let entry = state.entries.first(where: { ids.first == $0.id }) {
                Button("Copy the Entry") { copy(BSON.document(entry.raw).shell(width: 80)) }
                Button("Copy Namespace") { copy(entry.namespace) }
                Button("Show Only This Collection") {
                    namespace = entry.namespace
                    state.filter.namespace = entry.namespace
                }
            }
        }
        .overlay {
            if state.entries.isEmpty, !state.isLoading, state.error == nil {
                Text("No operations match.").foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(state.entries.count) operations")
            if state.isLoading { ProgressView().controlSize(.mini) }
            Spacer()
            if state.follows {
                Text("Following, every 2 seconds")
            } else if let readAt = state.readAt {
                Text("Read at \(readAt.formatted(date: .omitted, time: .standard))")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func windowText(_ window: MongoSession.OplogWindow) -> String {
        let size = String(localized: "\(Int64(window.usedBytes).formatted(.byteCount(style: .memory))) of \(Int64(window.maxBytes).formatted(.byteCount(style: .memory)))")
        guard let hours = window.hours else { return size }
        let span = hours >= 48 ? String(localized: "\(Int(hours / 24)) days") : hours >= 1 ? String(localized: "\(Int(hours)) h")
                                                                                         : String(localized: "\(Int(hours * 60)) min")
        return String(localized: "Window: \(span) · \(size)")
    }

    private func windowHelp(_ window: MongoSession.OplogWindow) -> String {
        guard let first = window.first else { return "" }
        return String(localized: "From \(first.formatted(date: .abbreviated, time: .standard)). A member down longer than the window needs a full resync.")
    }

    private func facts(_ entry: OplogEntry) -> [(LocalizedStringKey, String)] {
        var facts: [(LocalizedStringKey, String)] = [
            ("Time", entry.time.formatted(date: .abbreviated, time: .standard)),
            ("Timestamp", "Timestamp(\(entry.t), \(entry.i))"),
            ("Operation", entry.kind?.name ?? entry.op),
        ]
        if entry.batchSize > 1, let part = entry.part {
            facts.append((entry.inTransaction ? "Transaction" : "Batch", String(localized: "\(part + 1) of \(entry.batchSize)")))
        }
        if let id = entry.target?["_id"] ?? (entry.kind == .insert || entry.kind == .delete ? entry.object["_id"] : nil) {
            facts.append(("_id", id.shell(width: 200)))
        }
        return facts
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension OplogEntry.Kind {
    var name: String {
        switch self {
        case .insert: String(localized: "Insert")
        case .update: String(localized: "Update")
        case .delete: String(localized: "Delete")
        case .command: String(localized: "Command")
        case .noop: String(localized: "No-op")
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .insert: "Documents inserted"
        case .update: "Documents changed"
        case .delete: "Documents deleted"
        case .command: "Collections and indexes made or dropped, and other commands"
        case .noop: "Entries the primary writes to keep time when nothing else happens"
        }
    }

    var color: Color {
        switch self {
        case .insert: StudioColor.success
        case .update: .orange
        case .delete: StudioColor.failure
        case .command: .purple
        case .noop: .secondary
        }
    }
}

/// A document with a few facts above it, for the oplog's and the profiler's side.
struct MongoDocumentDetail: View {
    let title: Text
    let facts: [(LocalizedStringKey, String)]
    var extra: AnyView? = nil
    let document: BSON.Document

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                title.font(.headline).textSelection(.enabled)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                        GridRow {
                            Text(fact.0).foregroundStyle(.secondary)
                            Text(verbatim: fact.1).textSelection(.enabled)
                        }
                    }
                }
                .font(.callout)
                if let extra { extra }
                HStack {
                    Text("Entry").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(BSON.document(document).shell(width: 80), forType: .string)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                MongoCodeText(text: BSON.document(document).shell(width: 60), delta: -1)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Profiler

/// A database's profiler, as the mongo-compass extension sets it (off, slow operations, all; slowms) and opens
/// system.profile: the operations it recorded, slowest worth a look first by their plan and what they examined.
@MainActor
@Observable
final class MongoProfilerState {
    var database = ""
    var collection = ""
    var slowerThan = 0
    var picked: ProfiledOperation.ID?
    /// As the server has it, and as it's being set.
    private(set) var saved: MongoSession.Profiler?
    var edited = MongoSession.Profiler()
    private(set) var operations: [ProfiledOperation] = []
    private(set) var error: String?
    private(set) var isLoading = false
    var problem: String?

    func load(_ session: MongoSession) async {
        guard !database.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let profiler = try await session.profiler(database)
            saved = profiler
            edited = profiler
            operations = try await session.profiled(database, collection: collection, slowerThan: slowerThan, limit: 500)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func apply(_ session: MongoSession) async {
        do {
            try await session.setProfiler(database, edited)
        } catch {
            problem = error.localizedDescription
        }
        await load(session)
    }

    func clear(_ session: MongoSession) async {
        do {
            try await session.clearProfile(database)
        } catch {
            problem = error.localizedDescription
        }
        await load(session)
    }
}

struct MongoProfilerPage: View {
    let browser: MongoBrowser
    let session: MongoSession
    @State private var state = MongoProfilerState()
    @State private var order = [KeyPathComparator(\ProfiledOperation.time, order: .reverse)]
    @State private var asksToClear = false
    @State private var collection = ""

    private var databases: [String] {
        browser.databases.map(\.name).filter { !["local", "config"].contains($0) }
    }

    private var isSharded: Bool {
        if case .connected(let server) = browser.state { server.topology == "sharded" } else { false }
    }

    private var writes: Bool { !browser.connection.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if isSharded {
                ContentUnavailableView {
                    Label("The profiler runs on each shard", systemImage: "square.stack.3d.up")
                } description: {
                    Text("A mongos writes slow operations only to its log; system.profile is kept by each shard's members. Connect to a shard to read it.")
                }
            } else if let error = state.error, state.operations.isEmpty {
                ContentUnavailableView {
                    Label("The profiler can't be read", systemImage: "gauge.with.needle")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else {
                RememberedSplit(storageKey: "MongoProfilerShare", minLeading: 420, minTrailing: 300, defaultFraction: 0.38, hidesTrailing: picked == nil) {
                    VStack(spacing: 0) {
                        table
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let picked {
                        MongoDocumentDetail(title: Text(verbatim: picked.namespace), facts: facts(picked), extra: AnyView(command(picked)), document: picked.raw)
                            .id(picked.id)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task {
            if state.database.isEmpty { state.database = databases.first { !["admin"].contains($0) } ?? databases.first ?? "admin" }
            #if DEBUG
            // `-StudioMongoProfiler shop` opens that database's profiler.
            if let wanted = UserDefaults.standard.string(forKey: "StudioMongoProfiler") { state.database = wanted }
            #endif
            await state.load(session)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioMongoPick") { state.picked = state.operations.sorted(using: order).first?.id }
            #endif
        }
        .onChange(of: state.database) {
            state.picked = nil
            Task { await state.load(session) }
        }
        .onChange(of: state.slowerThan) { Task { await state.load(session) } }
        .onChange(of: state.collection) { Task { await state.load(session) } }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .confirmationDialog("Clear the profile of \(state.database)?", isPresented: $asksToClear) {
            Button("Clear", role: .destructive) { Task { await state.clear(session) } }
        } message: {
            Text("system.profile is dropped; the profiler is off for that moment, then set back as it was.")
        }
    }

    private var picked: ProfiledOperation? { state.operations.first { $0.id == state.picked } }

    private var changed: Bool { state.saved != nil && state.saved != state.edited }

    /// The profiler's settings and the list's filters on one line when they fit, on two when the pane is narrow —
    /// one line wider than the pane widened the page, which then showed centred and cut at both sides.
    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                settings
                Spacer(minLength: 4)
                filters
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { settings }
                HStack(spacing: 8) { Spacer(minLength: 0); filters }
            }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var settings: some View {
        Picker("Database", selection: $state.database) {
            ForEach(databases, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        .fixedSize()
        if !isSharded {
            Picker("Profiler", selection: $state.edited.level) {
                Text("Off").tag(0)
                Text("Slow").tag(1)
                Text("All").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!writes)
            .help(writes ? Text("Off; operations slower than the threshold; every operation (heavy, for short debugging)")
                         : Text("The project's MongoDB server is read-only, so the profiler isn't changed from here."))
            // Words keep their width: squeezed, "Slower than" stood as a column of single letters.
            HStack(spacing: 3) {
                Text("Slower than").fixedSize()
                TextField("ms", value: $state.edited.slowMS, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 54)
                    .multilineTextAlignment(.trailing)
                Text("ms").fixedSize()
            }
            .disabled(!writes)
            .help("slowms: an operation slower than this is slow — recorded at Slow, and written to the server's log")
            if changed {
                Button("Apply") { Task { await state.apply(session) } }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                Button("Revert") { if let saved = state.saved { state.edited = saved } }
                    .fixedSize()
            }
        }
    }

    @ViewBuilder private var filters: some View {
        if state.isLoading { ProgressView().controlSize(.mini) }
        if !isSharded {
            TextField("Collection", text: $collection, prompt: Text("Collection"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
                .onSubmit { state.collection = collection }
            Picker("Took", selection: $state.slowerThan) {
                Text("Any time").tag(0)
                ForEach([10, 100, 1000], id: \.self) { Text("≥ \($0) ms").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if writes {
                Button("Clear…") { asksToClear = true }
                    .disabled(state.operations.isEmpty)
                    .help("Empty system.profile")
                    .fixedSize()
            }
        }
    }

    private var table: some View {
        Table(state.operations.sorted(using: order), selection: $state.picked, sortOrder: $order) {
            TableColumn("Time", value: \.time) { operation in
                Text(operation.time.formatted(.dateTime.hour().minute().second()))
                    .monospacedDigit()
                    .help(operation.time.formatted(date: .complete, time: .complete))
            }
            .width(min: 64, ideal: 76)
            TableColumn("Operation", value: \.op) { operation in Text(verbatim: operation.op).lineLimit(1) }
                .width(min: 72, ideal: 90)
            TableColumn("Namespace", value: \.namespace) { operation in
                Text(verbatim: operation.namespace).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 90, ideal: 150)
            TableColumn("ms", value: \.millis) { operation in
                Text(verbatim: "\(operation.millis)")
                    .monospacedDigit()
                    .foregroundStyle(operation.millis >= state.edited.slowMS ? AnyShapeStyle(StudioColor.failure) : AnyShapeStyle(.primary))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 40, ideal: 56)
            TableColumn("Examined") { operation in
                Text(verbatim: examined(operation))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("Documents and index keys the server read")
            }
            .width(min: 70, ideal: 100)
            TableColumn("Returned") { operation in
                Text(verbatim: operation.returned.map(String.init) ?? "—").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64)
            TableColumn("Plan") { operation in
                Text(verbatim: operation.planSummary ?? "—")
                    .lineLimit(1)
                    .foregroundStyle(operation.planSummary == "COLLSCAN" ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .help(operation.planSummary == "COLLSCAN" ? "Every document read: no index fits" : "")
            }
            .width(min: 70, ideal: 140)
        }
        .contextMenu(forSelectionType: ProfiledOperation.ID.self) { ids in
            if let operation = state.operations.first(where: { ids.first == $0.id }) {
                Button("Copy the Command") { copy(operation.command) }
                Button("Copy the Entry") { copy(BSON.document(operation.raw).shell(width: 80)) }
            }
        }
        .overlay { empty }
    }

    @ViewBuilder private var empty: some View {
        if state.operations.isEmpty, !state.isLoading, state.error == nil, let saved = state.saved {
            VStack(spacing: 6) {
                switch saved.level {
                case 0:
                    Text("The profiler is off for \(state.database).")
                    if writes { Text("Choose Slow to record operations slower than \(saved.slowMS) ms, then Apply.").foregroundStyle(.secondary) }
                case 1: Text("No operation slower than \(saved.slowMS) ms has been recorded yet.")
                default: Text("Nothing recorded yet.")
                }
            }
            .multilineTextAlignment(.center)
            .padding(30)
        }
    }

    private var footer: some View {
        HStack {
            Text("\(state.operations.count) operations")
            Spacer()
            if state.saved?.level == 2 {
                Label("All operations are recorded; that slows the server. Set it back when done.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func examined(_ operation: ProfiledOperation) -> String {
        guard operation.docsExamined != nil || operation.keysExamined != nil else { return "—" }
        return String(localized: "\(operation.docsExamined ?? 0) docs · \(operation.keysExamined ?? 0) keys")
    }

    private func facts(_ operation: ProfiledOperation) -> [(LocalizedStringKey, String)] {
        var facts: [(LocalizedStringKey, String)] = [
            ("Time", operation.time.formatted(date: .abbreviated, time: .standard)),
            ("Operation", operation.op),
            ("Took", "\(operation.millis) ms"),
        ]
        if let plan = operation.planSummary { facts.append(("Plan", plan)) }
        if let docs = operation.docsExamined { facts.append(("Documents read", "\(docs)")) }
        if let keys = operation.keysExamined { facts.append(("Index keys read", "\(keys)")) }
        if let returned = operation.returned { facts.append(("Returned", "\(returned)")) }
        if let ratio = operation.examinedPerReturned, ratio >= 10 {
            facts.append(("Read per returned", ratio.formatted(.number.precision(.fractionLength(0...1)))))
        }
        if let user = operation.user, !user.isEmpty { facts.append(("User", user)) }
        if let app = operation.app, !app.isEmpty { facts.append(("Application", app)) }
        return facts
    }

    private func command(_ operation: ProfiledOperation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Command").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: operation.command)
                .font(.code(-0.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if operation.planSummary == "COLLSCAN", (operation.docsExamined ?? 0) > 1000 {
                Label("It read every document of the collection. An index on the fields it filters or sorts by would spare that.",
                      systemImage: "lightbulb")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
