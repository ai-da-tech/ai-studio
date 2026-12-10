import Secrets
import Store
import StudioArt
import SwiftUI
import TaskSources

/// Whether "Done" on a source's task first offers to answer its tracker.
enum ReportsBack {
    static func isOn(for sourceID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "ReportsBack.\(sourceID.uuidString)")
    }

    static func set(_ isOn: Bool, for sourceID: UUID) {
        UserDefaults.standard.set(isOn, forKey: "ReportsBack.\(sourceID.uuidString)")
    }
}

extension TaskWorkspace {
    /// The source a task came from, and the item's reference there.
    func origin(of task: ProjectTask) -> (source: TaskSourceConfig, reference: String)? {
        guard case .item(let sourceID, let reference, _) = task.source,
              let source = project.taskSources.first(where: { $0.id == sourceID }) else { return nil }
        return (source, reference)
    }

    /// Whether the task's tracker can be answered: it came from a source other than failing CI.
    func canReport(_ task: ProjectTask) -> Bool {
        guard let origin = origin(of: task) else { return false }
        if case .githubFailingCI = origin.source.kind { return false }
        return true
    }

    /// The comment the tracker gets: how the task ended, and its pull request.
    func reportComment(for task: ProjectTask) -> String {
        var answer = ""
        var pullRequest: URL?
        for entry in entries[task.id] ?? [] {
            switch entry.kind {
            case .turn(_, _, let text, _, let error, _) where error == nil && !text.isEmpty: answer = text
            case .published(_, _, let url?): pullRequest = url
            default: break
            }
        }
        var parts: [String] = []
        if !answer.isEmpty { parts.append(String(answer.prefix(2000))) }
        if let pullRequest { parts.append("Pull request: \(pullRequest.absoluteString)") }
        parts.append("— AI Studio")
        return parts.joined(separator: "\n\n")
    }
}

/// Answering the tracker a task came from: the comment and how the item moves on, both seen and changed by the
/// user before anything is sent.
struct ReportSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    /// Opened by "Done": the task is marked done afterwards, sent or not.
    let marksDone: Bool
    /// Opened as the task went back to work: the item is offered back too.
    var reopening = false
    let finish: () -> Void

    @State private var writer: (any ItemWriter)?
    @State private var outcomes: [TrackerOutcome] = []
    @State private var outcomeID: String?
    @State private var comment = ""
    /// The comment as made from the history, so a later history refreshes it unless the user changed it.
    @State private var madeComment = ""
    @State private var loading = true
    @State private var sending = false
    @State private var errorMessage: String?

    private var reference: String { workspace.origin(of: task)?.reference ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Report to the Tracker", subtitle: "A comment on \(reference) with how the task ended, and the item moved on if you choose")
            Divider()
            Form {
                Section {
                    if let writer {
                        LabeledContent("Tracker") { Text(verbatim: "\(writer.trackerName) · \(reference)") }
                    }
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if !outcomes.isEmpty {
                        Picker("Then", selection: $outcomeID) {
                            Text("Only comment").tag(String?.none)
                            ForEach(outcomes) { outcome in
                                Text(name(of: outcome)).tag(Optional(outcome.id))
                            }
                        }
                    }
                }
                Section("Comment") {
                    TextEditor(text: $comment)
                        .frame(minHeight: 180)
                        .scrollContentBackground(.hidden)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                if marksDone {
                    Button("Done Without Reporting") {
                        workspace.setStatus(.done, of: task, inTracker: false)
                        close()
                    }
                }
                Button(outcomeID == nil ? "Send Comment" : "Send and Move") { Task { await send() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(writer == nil || loading || (comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && outcomeID == nil))
            }
            .padding(16)
        }
        .frame(width: 600, height: 520)
        .disabled(sending)
        .task { await load() }
        .onChange(of: workspace.entries[task.id]?.count) {
            guard comment == madeComment, !reopening else { return }
            madeComment = workspace.reportComment(for: task)
            comment = madeComment
        }
    }

    /// GitHub's one outcome named in the user's language; trackers' own states as they are.
    private func name(of outcome: TrackerOutcome) -> String {
        guard writer?.trackerName == "GitHub" else { return outcome.name }
        return switch outcome.id {
        case "close": String(localized: "Close as completed")
        case "reopen": String(localized: "Reopen")
        default: outcome.name
        }
    }

    private func load() async {
        defer { loading = false }
        madeComment = reopening ? String(localized: "Back in work in AI Studio.") : workspace.reportComment(for: task)
        comment = madeComment
        guard let origin = workspace.origin(of: task) else {
            errorMessage = String(localized: "The task’s source is gone from the project.")
            return
        }
        do {
            guard let writer = try TaskSourceReport.writer(for: origin.source, vault: workspace.vault, mcpServers: workspace.project.mcpServers) else {
                errorMessage = String(localized: "This source has nothing to answer.")
                return
            }
            self.writer = writer
            outcomes = try await writer.outcomes(of: origin.reference)
            // The finishing one is suggested; the user can pick another or none.
            outcomeID = reopening ? outcomes.first(where: { !$0.isDone })?.id : outcomes.first(where: \.isDone)?.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func send() async {
        guard let writer else { return }
        sending = true
        errorMessage = nil
        defer { sending = false }
        let outcome = outcomes.first { $0.id == outcomeID }
        do {
            try await writer.report(reference, comment: comment, outcome: outcome)
            workspace.record(TaskEntry(taskID: task.id, kind: .reported(tracker: writer.trackerName, outcome: outcome.map(name(of:)))))
            if marksDone { workspace.setStatus(.done, of: task, inTracker: false) }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func close() {
        if let writer { Task { await writer.close() } }
        finish()
    }
}
