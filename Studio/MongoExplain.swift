import AppKit
import CodeEditing
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Explain

struct MongoExplainView: View {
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

struct MongoPlanNode: View {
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
