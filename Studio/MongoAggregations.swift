import AppKit
import CodeEditing
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Aggregations

struct MongoAggregationView: View {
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
struct MongoExportMenu: View {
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
struct MongoStagesView: View {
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
