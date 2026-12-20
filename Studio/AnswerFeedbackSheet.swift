import Store
import SwiftUI

struct AnswerFeedbackSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var ratings: [UUID: AnswerFeedback] = [:]
    @State private var loaded = false
    @State private var saving = false
    @State private var expanded = Set<UUID>()
    @State private var failure: String?
    @State private var dataset: ProjectDataset?
    @State private var exportPreview = ""
    @State private var exportError: String?
    @State private var reviewingExport = false
    @State private var unreviewedOnly = false

    var body: some View {
        let answers = (workspace.entries[task.id] ?? []).reversed().filter { $0.reviewableAnswer != nil }
        let visible = answers.filter { !unreviewedOnly || ratings[$0.id] == nil }
        VStack(alignment: .leading, spacing: 12) {
            Text("Rate answers").font(.title2.bold())
            Text(verbatim: task.title).lineLimit(2)
            Text("Your ratings update agent statistics only. They do not send messages or change the task status.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Toggle("Unrated only", isOn: $unreviewedOnly)
                Spacer()
                Text(verbatim: "\(ratings.count) / \(answers.count)").monospacedDigit()
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(visible) { entry in
                        if let answer = entry.reviewableAnswer {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(verbatim: "@" + answer.agent).bold()
                                    Text(entry.at, format: .dateTime.day().month().year().hour().minute().second())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button(expanded.contains(entry.id) ? "Collapse" : "Expand") {
                                        if !expanded.insert(entry.id).inserted { expanded.remove(entry.id) }
                                    }.buttonStyle(.link)
                                }
                                if case .turn(_, let prompt, _, _, _, _) = entry.kind {
                                    Text(verbatim: prompt).foregroundStyle(.secondary).lineLimit(expanded.contains(entry.id) ? nil : 2)
                                }
                                Text(verbatim: answer.text).lineLimit(expanded.contains(entry.id) ? nil : 5).textSelection(.enabled)
                                Picker("Rating", selection: Binding(get: { ratings[entry.id] }, set: { save($0, for: entry.id) })) {
                                    Text("Unrated").tag(AnswerFeedback?.none)
                                    Text("Accepted answer").tag(AnswerFeedback?.some(.accepted))
                                    Text("Needs rework").tag(AnswerFeedback?.some(.rework))
                                }.pickerStyle(.segmented).labelsHidden().disabled(!loaded || saving)
                            }
                            .padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            .overlay {
                if visible.isEmpty { Text("No answers to rate").foregroundStyle(.secondary) }
            }
            HStack {
                Spacer()
                Button("Project dataset…") {
                    guard let store = workspace.store else { return }
                    failure = nil
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            dataset = try await Task.detached(priority: .userInitiated) { [project = task.projectID] in
                                try store.projectDataset(project)
                            }.value
                        } catch ProjectDataset.Failure.insufficientGroups {
                            failure = String(localized: "Accept answers in at least three independent tasks first.")
                        } catch { failure = error.localizedDescription }
                    }
                }.disabled(!loaded || saving)
                Button("Export accepted answers…") {
                    do {
                        exportPreview = try AnswerDataset.export(Array(answers), ratings: ratings)
                        exportError = nil
                        reviewingExport = true
                    } catch { failure = error.localizedDescription }
                }.disabled(!loaded || saving || !ratings.values.contains(.accepted))
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            }
        }
        .padding(20).frame(width: 650, height: 560)
        .interactiveDismissDisabled(saving)
        .sheet(item: $dataset) { DatasetPreview(dataset: $0) }
        .sheet(isPresented: $reviewingExport) {
            VStack(alignment: .leading) {
                Text("Check prompts and answers for secrets before saving.").bold()
                if let exportError { Text(verbatim: exportError).foregroundStyle(.red) }
                TextEditor(text: $exportPreview).font(.body.monospaced())
                HStack {
                    Button("Cancel") { reviewingExport = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Save JSONL…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "examples.jsonl"
                        guard panel.runModal() == .OK, let url = panel.url else { return }
                        do {
                            try AnswerDataset.validate(exportPreview)
                            try exportPreview.write(to: url, atomically: true, encoding: .utf8)
                            reviewingExport = false
                        } catch { exportError = error.localizedDescription }
                    }.disabled(exportPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding().frame(width: 580, height: 410)
        }
        .task {
            guard let store = workspace.store else { failure = String(localized: "Task history is unavailable."); return }
            do {
                ratings = try await Task.detached(priority: .userInitiated) { [id = task.id] in
                    try store.feedback(for: id)
                }.value
                loaded = true
            } catch { failure = error.localizedDescription }
        }
    }

    private func save(_ rating: AnswerFeedback?, for entry: UUID) {
        guard loaded, !saving, let store = workspace.store else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                let saved = try await Task.detached(priority: .userInitiated) { [id = task.id] in
                    try store.setFeedback(rating, entryID: entry, taskID: id)
                }.value
                if saved { ratings[entry] = rating }
                else { failure = String(localized: "This answer is no longer available.") }
            } catch { failure = error.localizedDescription }
        }
    }
}

struct DatasetPreview: View {
    let dataset: ProjectDataset
    @State private var training = false
    @Environment(\.dismiss) private var dismiss
    @State private var selected = 0
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project training dataset").font(.title2.bold())
            Text("Accepted answers only. Each task and its subtasks stay together. Check all three files for secrets before saving.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("File", selection: $selected) {
                ForEach(dataset.files.indices, id: \.self) { i in
                    Text(verbatim: ProjectDataset.names[i] + " (\(dataset.files[i].split(separator: "\n").count))").tag(i)
                }
            }.pickerStyle(.segmented)
            ScrollView {
                Text(verbatim: dataset.files[selected]).font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.id(selected)
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Train adapter…") { training = true }
                    .sheet(isPresented: $training) { AdapterTrainingSheet(dataset: dataset) }
                Button("Save three files…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    guard panel.runModal() == .OK, let parent = panel.url else { return }
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            let folder = try await Task.detached { [dataset] in try dataset.save(in: parent) }.value
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
        }.padding(20).frame(width: 600, height: 480).disabled(saving).interactiveDismissDisabled(saving)
    }
}
