import Databases
import StudioArt
import SwiftUI

/// The recent and saved MongoDB queries, as mongo-compass's Query History and My Queries keep them: one library
/// for every connection, written to AI Studio's folder after each change.
@MainActor
@Observable
final class MongoQueries {
    static let shared = MongoQueries()

    private(set) var library = MongoQueryLibrary.load()

    func change(_ edit: (inout MongoQueryLibrary) -> Void) {
        edit(&library)
        try? library.write()
    }
}

/// The clock beside Find or Run: the collection's saved queries and the recent ones; picking one puts it back in the
/// bar (and runs a find). The query in the bar can be saved under a name.
struct MongoQueryHistoryButton: View {
    let kind: MongoQueryRecord.Kind
    let connection: String
    let database: String
    let collection: String
    /// What the bar holds now, as a record.
    let current: () -> MongoQueryRecord
    let apply: (MongoQueryRecord) -> Void

    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .buttonStyle(.borderless)
        .help(kind == .find ? "Saved and recent queries of this collection" : "Saved and recent pipelines of this collection")
        .accessibilityLabel("History")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            MongoQueryHistoryList(kind: kind, connection: connection, database: database, collection: collection, current: current) { record in
                shown = false
                apply(record)
            }
        }
        #if DEBUG
        // `-StudioMongoHistory YES` opens the list, for screenshots.
        .task {
            guard UserDefaults.standard.bool(forKey: "StudioMongoHistory") else { return }
            try? await Task.sleep(for: .seconds(4))
            shown = true
        }
        #endif
    }
}

private struct MongoQueryHistoryList: View {
    let kind: MongoQueryRecord.Kind
    let connection: String
    let database: String
    let collection: String
    let current: () -> MongoQueryRecord
    let pick: (MongoQueryRecord) -> Void

    @State private var queries = MongoQueries.shared
    @State private var hovered: MongoQueryRecord.ID?

    private var saved: [MongoQueryRecord] { queries.library.saved(connection, database, collection, kind: kind) }
    private var recent: [MongoQueryRecord] { queries.library.recent(connection, database, collection, kind: kind) }

    var body: some View {
        VStack(spacing: 0) {
            if saved.isEmpty && recent.isEmpty {
                Text(kind == .find ? "Queries you run here are kept, and the ones you save stay at the top." : "Pipelines you run here are kept, and the ones you save stay at the top.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .padding(.horizontal, 20)
            } else {
                // As tall as the rows, scrolling past 380 points.
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
                .frame(maxHeight: 380)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Button(kind == .find ? "Save This Query…" : "Save This Pipeline…") { save(current()) }
                    .disabled(current().isEmpty || queries.library.isSaved(current()))
                Spacer()
                Button("Clear Recent") { queries.change { $0.clearRecent(connection, database, collection, kind: kind) } }
                    .disabled(recent.isEmpty)
            }
            .controlSize(.small)
            .padding(10)
        }
        .frame(width: 480)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !saved.isEmpty {
                header("Saved")
                ForEach(saved) { row($0) }
            }
            if !recent.isEmpty {
                header("Recent")
                ForEach(recent) { row($0) }
            }
        }
        .padding(.vertical, 6)
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func row(_ record: MongoQueryRecord) -> some View {
        let isSaved = record.name != nil || queries.library.isSaved(record)
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if let name = record.name {
                    Text(verbatim: name).font(.callout.weight(.medium))
                }
                Text(verbatim: record.summary)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text(verbatim: details(record)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hovered == record.id {
                Button { isSaved ? unsave(record) : save(record) } label: {
                    Image(systemName: isSaved ? "star.fill" : "star")
                }
                .buttonStyle(.borderless)
                .help(isSaved ? "Don’t keep it saved" : "Save it under a name")
                if record.name != nil {
                    Button { rename(record) } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help("Rename")
                } else {
                    Button { queries.change { $0.forget(record.id) } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Forget it")
                }
            } else if isSaved && record.name == nil {
                Image(systemName: "star.fill").foregroundStyle(.tertiary).font(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(hovered == record.id ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovered = $0 ? record.id : (hovered == record.id ? nil : hovered) }
        .onTapGesture { pick(record) }
        .help(kind == .find ? "Put it in the query bar and find" : "Put it in the pipeline")
    }

    private func details(_ record: MongoQueryRecord) -> String {
        var parts = [record.date.formatted(.relative(presentation: .named))]
        if let count = record.count {
            parts.append(kind == .find ? String(localized: "\(count) matched") : String(localized: "\(count) documents"))
        }
        if let elapsed = record.elapsedMS { parts.append("\(elapsed) ms") }
        return parts.joined(separator: " · ")
    }

    private func save(_ record: MongoQueryRecord) {
        guard let name = TextPrompt.ask(String(localized: "Save the Query"), detail: String(localized: "A name for it in \(database).\(collection)."),
                                        value: ""), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        queries.change { _ = $0.save(record, as: name) }
    }

    private func rename(_ record: MongoQueryRecord) {
        guard let name = TextPrompt.ask(String(localized: "Rename the Query"), detail: "", value: record.name ?? ""),
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        queries.change { $0.rename(record.id, to: name) }
    }

    private func unsave(_ record: MongoQueryRecord) {
        queries.change { library in
            for saved in library.saved where saved.asksTheSame(as: record) { library.forget(saved.id) }
        }
    }
}
