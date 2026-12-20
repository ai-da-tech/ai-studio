import LocalInference
import Store
import SwiftUI
import UniformTypeIdentifiers

struct AdapterEvaluationSheet: View {
    let dataset: ProjectDataset
    let model: URL
    @State var adapter: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var processing = false
    @State private var job: Task<Void, Never>?
    @State private var done = 0
    @State private var evaluation: AdapterEvaluation?
    @State private var votes: [Int: AdapterEvaluation.Vote] = [:]
    @State private var answerPosition = ScrollPosition(edge: .top)
    @State private var showReference = false
    @State private var showMetrics = false
    @State private var confirmFinish = false
    @State private var result: AdapterEvaluation.Summary?
    private var revealed: Bool { result != nil }
    @State private var index = 0
    @State private var failure: String?
    @State private var directAnswers = false
    @State private var count = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Blind comparison").font(.title2.bold())
                Spacer()
                if processing {
                    ProgressView().controlSize(.small)
                } else if let job {
                    Button("Stop", role: .destructive) { job.cancel() }
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            if let evaluation {
                review(evaluation).disabled(processing)
            } else {
                Text("Both versions answer test.jsonl locally without tools. References are kept separate. Local generation waits until the comparison ends.")
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Base model") { Text(verbatim: model.lastPathComponent) }
                HStack {
                    Button("Choose LoRA adapter…") {
                        let panel = NSOpenPanel()
                        if let type = UTType(filenameExtension: "gguf") { panel.allowedContentTypes = [type] }
                        if panel.runModal() == .OK { adapter = panel.url; failure = nil }
                    }.disabled(job != nil)
                    if let adapter { Text(verbatim: adapter.path).lineLimit(1).truncationMode(.middle).help(adapter.path) }
                }
                Text("Keep the training record next to the adapter. Use the same train.jsonl and valid.jsonl files.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Request direct answers without thinking when supported", isOn: $directAnswers)
                    .disabled(job != nil)
                Spacer()
                if job != nil {
                    ProgressView(value: Double(done), total: Double(max(1, count * 2))) {
                        Text("Generated \(done) of \(count * 2) answers")
                    }
                } else if let adapter {
                    Button("Compare on \(count) test examples") { start(adapter) }
                        .buttonStyle(.borderedProminent).disabled(count == 0)
                }
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(20).frame(minWidth: 650, idealWidth: 820, minHeight: 470, idealHeight: 630)
        .interactiveDismissDisabled(job != nil || processing)
        .onDisappear { job?.cancel() }
        .task { count = await Task.detached { [dataset] in dataset.files[2].split(separator: "\n").count }.value }
    }

    private func start(_ file: URL) {
        guard job == nil else { return }
        done = 0
        failure = nil
        job = Task {
            defer { job = nil }
            do {
                evaluation = try await AdapterEvaluation.run(model: model, adapter: file, dataset: dataset, directAnswers: directAnswers) { n, _ in
                    await MainActor.run { done = n }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func finish(_ run: AdapterEvaluation) {
        processing = true
        Task {
            defer { processing = false }
            result = await run.calculateSummary(votes: votes)
        }
    }

    @ViewBuilder private func review(_ run: AdapterEvaluation) -> some View {
        let pair = run.pairs[index]
        HStack {
            Button { index -= 1 } label: { Image(systemName: "chevron.left") }.keyboardShortcut(.leftArrow, modifiers: .command).disabled(index == 0)
            Text(verbatim: "\(index + 1) / \(run.pairs.count)").monospacedDigit()
            Button { index += 1 } label: { Image(systemName: "chevron.right") }.keyboardShortcut(.rightArrow, modifiers: .command).disabled(index + 1 == run.pairs.count)
            if revealed {
                Divider().frame(height: 14)
                if votes[pair.id] == .first || votes[pair.id] == .second {
                    Text("Better answer").foregroundStyle(.secondary)
                }
                switch votes[pair.id] {
                case .first: Text(verbatim: "A").bold()
                case .second: Text(verbatim: "B").bold()
                case .tie: Text("Tie")
                case .neither: Text("Neither")
                case nil: Text("Unrated")
                }
            }
            Spacer()
            if !revealed && votes.count < run.pairs.count {
                Button("Next unrated") {
                    for offset in 1...run.pairs.count {
                        let next = (index + offset) % run.pairs.count
                        if votes[run.pairs[next].id] == nil {
                            index = next
                            break
                        }
                    }
                }
            }
            if let result, result.base.review != nil {
                Menu("Review mismatches") {
                    mismatchButton("Base model", result.base)
                    mismatchButton("With adapter", result.adapted)
                }.fixedSize()
            } else {
                Text("Rated \(votes.count) of \(run.pairs.count)")
            }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: pair.prompt).bold().fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("Reference answer", isExpanded: $showReference) {
                    Text(verbatim: pair.reference).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                AnswerColumns {
                    answer(pair.first, label: "A", adapted: pair.adaptedFirst)
                    answer(pair.second, label: "B", adapted: !pair.adaptedFirst)
                }.overlay { Rectangle().fill(.separator).frame(width: 1) }
            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($answerPosition)
        .onChange(of: pair.id) {
            showReference = false
            answerPosition.scrollTo(edge: .top)
        }
        if let stats = result {
            Divider()
            DisclosureGroup(isExpanded: $showMetrics) {
                Grid(alignment: .trailing, horizontalSpacing: 18) {
                    GridRow {
                        Text("All answers")
                        Text("Mean time")
                        Text("Truncated")
                        Text("Empty answers")
                        Text("Exact matches")
                    }.foregroundStyle(.secondary)
                    performance("Base model", stats.base)
                    performance("With adapter", stats.adapted)
                    if let base = stats.base.review, let adapted = stats.adapted.review {
                        GridRow {
                            Text("Code review")
                            Text("Bugs found")
                            Text("False alarms")
                            Text("Missed bugs")
                            Text("Invalid replies")
                        }.foregroundStyle(.secondary)
                        reviewCounts("Base model", base)
                        reviewCounts("With adapter", adapted)
                    }
                }.font(.callout).monospacedDigit()
            } label: {
                if votes.isEmpty {
                    HStack {
                        Text("Exact matches")
                        Text("Base model").foregroundStyle(.secondary)
                        Text(verbatim: "\(stats.base.exactMatches)/\(run.pairs.count)")
                        Text("With adapter").foregroundStyle(.secondary)
                        Text(verbatim: "\(stats.adapted.exactMatches)/\(run.pairs.count)")
                    }.monospacedDigit()
                } else {
                    Text("Base: \(stats.baseWins) · Adapter: \(stats.adapterWins) · Ties: \(stats.ties) · Neither: \(stats.neither)")
                        .monospacedDigit()
                }
            }
            Button("Save metrics without text…") {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "comparison.json"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                failure = nil
                processing = true
                Task {
                    defer { processing = false }
                    do { try await run.saveReport(votes: votes, to: url) }
                    catch { failure = error.localizedDescription }
                }
            }
        } else {
            Picker("Better answer", selection: Binding<AdapterEvaluation.Vote?>(get: { votes[pair.id] }, set: { votes[pair.id] = $0 })) {
                Text("Unrated").tag(AdapterEvaluation.Vote?.none)
                Text(verbatim: "A").tag(Optional(AdapterEvaluation.Vote.first))
                Text("Tie").tag(Optional(AdapterEvaluation.Vote.tie))
                Text(verbatim: "B").tag(Optional(AdapterEvaluation.Vote.second))
                Text("Neither").tag(Optional(AdapterEvaluation.Vote.neither))
            }.pickerStyle(.segmented)
            Button {
                if votes.count == run.pairs.count { finish(run) }
                else { confirmFinish = true }
            } label: {
                if votes.isEmpty { Text("View results without ratings") }
                else { Text("Finish rating and reveal models") }
            }
            .confirmationDialog("Finish with unrated answers?", isPresented: $confirmFinish, titleVisibility: .visible) {
                Button("Reveal models and lock ratings") { finish(run) }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func mismatchButton(_ title: LocalizedStringKey, _ stats: AdapterEvaluation.Summary.Performance) -> some View {
        Button {
            if let line = stats.mismatchLines.first(where: { $0 > index + 1 }) ?? stats.mismatchLines.first {
                index = line - 1
            }
        } label: {
            Text(title)
        }.disabled(stats.mismatchLines.isEmpty)
    }

    private func reviewCounts(_ title: LocalizedStringKey, _ counts: AdapterEvaluation.Summary.Review) -> some View {
        GridRow {
            Text(title)
            Text(verbatim: String(counts.hits))
            Text(verbatim: String(counts.falseAlarms))
            Text(verbatim: String(counts.misses))
            Text(verbatim: String(counts.invalid))
        }
    }

    private func performance(_ title: LocalizedStringKey, _ stats: AdapterEvaluation.Summary.Performance) -> some View {
        GridRow {
            Text(title)
            Text(Duration.seconds(stats.meanSeconds).formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 2))))
            Text(verbatim: String(stats.truncated))
            Text(verbatim: String(stats.empty))
            Text(verbatim: String(stats.exactMatches))
        }
    }

    private func answer(_ reply: AdapterEvaluation.Answer, label: String, adapted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: label).bold()
                if revealed {
                    Text(adapted ? "With adapter" : "Base model")
                    let elapsed = Duration.seconds(reply.seconds)
                    if reply.seconds < 1 {
                        Text(elapsed.formatted(.units(allowed: [.milliseconds], width: .abbreviated)))
                    } else {
                        Text(elapsed.formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))
                    }
                }
            }
            if reply.truncated { Text("Token limit reached").foregroundStyle(.orange) }
            if reply.text.isEmpty { Text("No visible answer").foregroundStyle(.secondary) }
            else { Text(verbatim: reply.text).fixedSize(horizontal: false, vertical: true) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Measure each long reply only at its final column width.
private struct AnswerColumns: Layout {
    private let gutter: CGFloat = 15

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 600
        let column = ProposedViewSize(width: max(0, (width - gutter) / 2), height: nil)
        return CGSize(width: width, height: subviews.map { $0.sizeThatFits(column).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = max(0, (bounds.width - gutter) / 2)
        for (index, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(index) * (width + gutter), y: bounds.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: width, height: nil))
        }
    }
}
