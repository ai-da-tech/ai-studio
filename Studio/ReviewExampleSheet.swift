import Store
import SwiftUI

struct ReviewExampleSheet: View {
    let diff: String
    let gitLab: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var hunks: [ReviewHunk] = []
    @State private var selection = 0
    @State private var patch = ""
    @State private var instruction = String(localized: "Review this change for correctness.")
    @State private var answer = ""
    @State private var errorText: String?
    @State private var busy = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Review training example").font(.headline)
            if let errorText { Text(verbatim: errorText).foregroundStyle(.red) }
            if !hunks.isEmpty {
                Picker("Change", selection: $selection) {
                    ForEach(hunks) { hunk in
                        Text(verbatim: "\(hunk.id + 1) · \(hunk.path)").tag(hunk.id)
                    }
                }.onChange(of: selection, initial: true) {
                    patch = hunks.first { $0.id == selection }?.patch ?? ""
                    answer = ""
                    errorText = nil
                }
                TextField("Instruction", text: $instruction, axis: .vertical)
                TextEditor(text: $patch).font(.body.monospaced())
                Text("Corrected reference answer")
                TextEditor(text: $answer)
                Text("Check prompts and answers for secrets before saving.").font(.caption)
            } else if busy { ProgressView() }
            else { Text("No eligible text changes in this review.") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save JSONL…") { save(dataset: false) }.disabled(answer.isEmpty)
                Button("Add to dataset copy…") { save(dataset: true) }.disabled(answer.isEmpty)
            }
        }.padding(18).frame(width: 650, height: 540).disabled(busy).interactiveDismissDisabled(busy)
        .task {
            hunks = await Task.detached { [diff, gitLab] in ReviewHunk.parse(diff, gitLab: gitLab) }.value
            selection = hunks.first?.id ?? 0
            busy = false
        }
    }

    private func save(dataset: Bool) {
        guard let hunk = hunks.first(where: { $0.id == selection }) else { return }
        let panel: NSSavePanel
        if dataset {
            let folder = NSOpenPanel()
            folder.canChooseDirectories = true
            folder.canChooseFiles = false
            folder.message = String(localized: "Choose a dataset. A new copy will be saved next to it.")
            panel = folder
        } else {
            panel = NSSavePanel()
            panel.nameFieldStringValue = "review.jsonl"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let saved = try await Task.detached { [instruction, patch, answer] in
                    let row = try hunk.example(instruction: instruction, editedPatch: patch, answer: answer)
                    if dataset {
                        let updated = try ProjectDataset.open(in: url).addingTrainingExample(row)
                        return try updated.save(in: url.deletingLastPathComponent())
                    }
                    try (row + "\n").write(to: url, atomically: true, encoding: .utf8)
                    return url
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([saved])
                dismiss()
            } catch { errorText = error.localizedDescription }
        }
    }
}
