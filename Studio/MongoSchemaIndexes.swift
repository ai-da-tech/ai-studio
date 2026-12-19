import AppKit
import CodeEditing
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Schema

struct MongoSchemaView: View {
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
                    .buttonStyle(.glassProminent)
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
                                    .font(.code(0, weight: row.depth == 0 ? .medium : .regular))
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

struct MongoIndexesView: View {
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

struct MongoIndexEditor: View {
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
                Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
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
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 240)
    }
}
