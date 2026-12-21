import Store
import SwiftUI

struct TaskActivitySummary: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    let entries: [TaskEntry]
    @State private var pending: TaskStore.Draft?

    var body: some View {
        let turns = entries.compactMap { entry -> (String, Int, Bool)? in
            guard case .turn(let role, _, _, let steps, let error, _) = entry.kind else { return nil }
            return (role, steps.count, error != nil)
        }
        let peak = max(1, turns.map(\.1).max() ?? 1)
        VStack(alignment: .leading) {
            if task.status == .waiting, let pending {
                Text("Interrupted request").bold()
                Text(verbatim: pending.text).lineLimit(4).textSelection(.enabled)
                ForEach(Array(pending.files.enumerated()), id: \.offset) { _, file in
                    Label(file.lastPathComponent, systemImage: FileManager.default.fileExists(atPath: file.path) ? "paperclip" : "exclamationmark.triangle")
                }
                Button("Restore to draft") {
                    let session = workspace.session(for: task)
                    guard !session.isRunning else { return }
                    session.draft = [session.draft, pending.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    for file in pending.files where file.isFileURL && FileManager.default.fileExists(atPath: file.path) && !session.draftFiles.contains(file) {
                        session.draftFiles.append(file)
                    }
                    self.pending = nil
                }
            }
            if !turns.isEmpty {
                DisclosureGroup("Tool calls by turn") {
                    ForEach(Array(turns.suffix(12).enumerated()), id: \.offset) { _, row in
                        HStack {
                            Text(verbatim: "@" + row.0).lineLimit(1)
                            ProgressView(value: Double(row.1), total: Double(peak)).tint(row.2 ? .red : .accentColor)
                            Text(verbatim: String(row.1)).monospacedDigit()
                            if row.2 { Image(systemName: "exclamationmark.triangle") }
                        }
                    }
                }
            }
        }
        .task(id: task.status) {
            pending = task.status == .waiting ? try? workspace.store?.interruptedDraft(for: task.id) : nil
        }
    }
}
