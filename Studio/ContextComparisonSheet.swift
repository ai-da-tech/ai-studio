import LocalInference
import SwiftUI

struct ContextComparisonSheet: View {
    let settings: EngineSettings
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var rules = ""
    @State private var code = ""
    @State private var task: Task<Void, Never>?
    @State private var done = 0
    @State private var result: ContextComparison?
    @State private var failure: String?

    private func title(_ variant: ContextComparison.Variant) -> LocalizedStringKey {
        switch variant {
        case .baseline: "Prompt only"
        case .rules: "With project rules"
        case .code: "With rules and code"
        }
    }

    private func seconds(_ value: Double) -> String {
        Duration.seconds(value).formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 2)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare project context").font(.title2.bold())
            Text(verbatim: settings.model).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if let result {
                LabeledContent("Engine preparation") { Text(verbatim: seconds(result.loadSeconds)) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(result.rows) { row in
                            Text(title(row.id)).bold()
                            HStack {
                                LabeledContent("First text") { Text(verbatim: row.first.map(seconds) ?? "—") }
                                LabeledContent("Total time") { Text(verbatim: seconds(row.total)) }
                                if let peak = row.peakMemory {
                                    LabeledContent("Peak memory") {
                                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: peak), countStyle: .memory))
                                    }
                                }
                            }.font(.caption).monospacedDigit()
                            if row.truncated { Text("Token limit reached").foregroundStyle(.orange) }
                            if row.text.isEmpty { Text("No visible answer").foregroundStyle(.secondary) }
                            Text(verbatim: row.text).fixedSize(horizontal: false, vertical: true)
                            Divider()
                        }
                    }.textSelection(.enabled)
                }
            } else {
                Text("Three independent local requests, no tools. Only the last request includes the code below.")
                    .font(.caption).foregroundStyle(.secondary)
                Group {
                    Text("Test prompt")
                    TextEditor(text: $prompt)
                    Text("Project rules")
                    TextEditor(text: $rules)
                    Text("Relevant code")
                    TextEditor(text: $code).font(.body.monospaced())
                }.disabled(task != nil)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if let task {
                    ProgressView(value: Double(done), total: 3)
                    Button("Stop") { task.cancel() }
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if result != nil {
                        Button("Edit inputs") { result = nil }
                    } else {
                        Button("Compare") {
                            failure = nil
                            done = 0
                            task = Task {
                                defer { task = nil }
                                do {
                                    result = try await ContextComparison.run(settings: settings, prompt: prompt, rules: rules, code: code) { done = $0 }
                                } catch { if !Task.isCancelled { failure = error.localizedDescription } }
                            }
                        }.disabled([prompt, rules, code].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    }
                }
            }
        }.padding(20).frame(minWidth: 660, idealWidth: 760, minHeight: 520, idealHeight: 620)
            .interactiveDismissDisabled(task != nil).onDisappear { task?.cancel() }
    }
}
