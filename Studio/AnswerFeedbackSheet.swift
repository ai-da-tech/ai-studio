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
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            }
        }
        .padding(20).frame(width: 650, height: 560)
        .interactiveDismissDisabled(saving)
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
