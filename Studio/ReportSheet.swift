import UniformTypeIdentifiers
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
        // Whole: Jira takes 32,767 characters a comment, GitHub 65,536; only a longer answer is cut, at a paragraph.
        if !answer.isEmpty { parts.append(Self.fitting(answer, in: 30_000)) }
        if let pullRequest { parts.append("Pull request: \(pullRequest.absoluteString)") }
        parts.append("— AI Studio")
        return parts.joined(separator: "\n\n")
    }

    /// The text up to `limit` characters, cut after its last whole paragraph and said to be cut.
    static func fitting(_ text: String, in limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        let cut = head.range(of: "\n\n", options: .backwards).map { head[..<$0.lowerBound] } ?? head
        return String(cut) + "\n\n…"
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
    /// Text the user selected in the conversation: the comment is it alone (the user, 2026-12-14: only what I
    /// select should go, not the whole last answer).
    var selection: String?
    let finish: () -> Void

    @State private var writer: (any ItemWriter)?
    @State private var outcomes: [TrackerOutcome] = []
    @State private var outcomeID: String?
    @State private var comment = ""
    /// The comment as made from the history, so a later history refreshes it unless the user changed it.
    @State private var madeComment = ""
    @State private var loading = true
    @State private var loadedSource: TaskSourceConfig?
    @State private var choosingUpload = false
    @State private var pendingUpload: TrackerUpload?
    @State private var uploaded: String?
    @State private var sending = false
    @State private var errorMessage: String?
    /// Who the item goes to: unchanged unless the user picks someone, or nobody.
    @State private var assignee = Assignee.unchanged
    @State private var personQuery = ""
    @State private var people: [TrackerPerson] = []
    @State private var findingPeople = false

    enum Assignee: Hashable {
        case unchanged, nobody
        case person(TrackerPerson)
    }

    private var reference: String { workspace.origin(of: task)?.reference ?? "" }

    private var hasComment: Bool { !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// "Keep “In Progress”", or the status as it is when the tracker's isn't known.
    private var keepTitle: String {
        if let state = task.trackerState, !state.isEmpty { return String(localized: "Keep “\(state)”") }
        return String(localized: "Keep the Current Status")
    }

    private var sendTitle: LocalizedStringKey {
        if !hasComment, outcomeID == nil, assignee != .unchanged { return "Reassign" }
        return outcomeID == nil ? "Send Comment" : "Send and Move"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Report to the Tracker", subtitle: reference.isEmpty
                ? "A comment on the task’s item with how the task ended, the item moved on or given to someone else if you choose"
                : "A comment on \(reference) with how the task ended, the item moved on or given to someone else if you choose")
            Divider()
            Form {
                Section {
                    if let writer {
                        LabeledContent("Tracker") { Text(verbatim: "\(writer.trackerName) · \(reference)") }
                    }
                    if writer?.uploader != nil, !loading {
                        Button("Upload a file to Jira…", systemImage: "paperclip") { choosingUpload = true }
                        if let uploaded {
                            Text("Uploaded to Jira: \(uploaded)").font(.caption).textSelection(.enabled)
                        }
                    }
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if !outcomes.isEmpty {
                        Picker("Then", selection: $outcomeID) {
                            Text(keepTitle).tag(String?.none)
                            ForEach(outcomes) { outcome in
                                Text(name(of: outcome)).tag(Optional(outcome.id))
                            }
                        }
                        if marksDone, let outcome = outcomes.first(where: { $0.id == outcomeID }), !outcome.isDone {
                            Text("The task stays open here: the item doesn’t move to a finished state.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let writer, writer.canAssign, !loading {
                    Section("Assignee") {
                        Picker("Give to", selection: $assignee) {
                            Text("Keep as it is").tag(Assignee.unchanged)
                            Text("Nobody").tag(Assignee.nobody)
                            if case .person(let chosen) = assignee, !people.contains(chosen) {
                                Text(verbatim: chosen.name).tag(Assignee.person(chosen))
                            }
                            ForEach(people) { person in
                                Text(verbatim: person.email.map { "\(person.name) · \($0)" } ?? person.name).tag(Assignee.person(person))
                            }
                        }
                        HStack {
                            TextField("Find a person", text: $personQuery, prompt: Text("Name or email"))
                            if findingPeople { ProgressView().controlSize(.small) }
                        }
                    }
                    .task(id: personQuery) { await findPeople() }
                }
                Section {
                    TextEditor(text: $comment)
                        .frame(minHeight: 180)
                        .scrollContentBackground(.hidden)
                } header: {
                    HStack {
                        Text("Comment")
                        Spacer()
                        if let selection, !reopening {
                            if comment == selection {
                                Text("The text you selected").foregroundStyle(.secondary)
                                Button("Use the Full Report") { comment = madeComment }
                                    .buttonStyle(.link)
                            } else if comment == madeComment {
                                Button("Use the Selected Text") { comment = selection }
                                    .buttonStyle(.link)
                            }
                        }
                    }
                    .font(.callout)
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
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                if marksDone {
                    Button("Done Without Reporting") {
                        workspace.setStatus(.done, of: task, inTracker: false)
                        close()
                    }
                }
                Button(sendTitle) { Task { await send() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(writer == nil || loading || (!hasComment && outcomeID == nil && assignee == .unchanged))
            }
            .padding(16)
        }
        .frame(width: 600, height: 600)
        .disabled(sending)
        .fileImporter(isPresented: $choosingUpload, allowedContentTypes: [.data]) { result in
            Task {
                sending = true
                defer { sending = false }
                do { pendingUpload = try await TrackerUpload.read(result.get()) }
                catch { errorMessage = error.localizedDescription }
            }
        }
        .alert("Upload to Jira?", isPresented: Binding(get: { pendingUpload != nil }, set: { if !$0 { pendingUpload = nil } }),
               presenting: pendingUpload) { file in
            Button("Upload") {
                guard let uploader = writer?.uploader, !sending else { return }
                guard let current = workspace.task(task.id), let origin = workspace.origin(of: current),
                      origin.source == loadedSource, origin.reference == reference else {
                    errorMessage = String(localized: "Task changed. Review the current values and try again.")
                    return
                }
                sending = true
                uploaded = nil
                errorMessage = nil
                Task {
                    defer { sending = false }
                    do {
                        try await uploader.upload(file, to: origin.reference)
                        uploaded = file.name
                    } catch { errorMessage = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text("Send \(file.name) (\(file.data.count.formatted(.byteCount(style: .file)))) to \(reference) now? Cancelling the report won’t undo this upload.")
        }
        .task { await load() }
        .onChange(of: workspace.entries[task.id]?.count) {
            guard comment == madeComment, !reopening, selection == nil || comment != selection else { return }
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
        comment = selection ?? madeComment
        guard let origin = workspace.origin(of: task) else {
            errorMessage = String(localized: "The task’s source is gone from the project.")
            return
        }
        do {
            guard let writer = try TaskSourceReport.writer(for: origin.source, vault: workspace.vault, mcpServers: workspace.project.mcpServers) else {
                errorMessage = String(localized: "This source has nothing to answer.")
                return
            }
            loadedSource = origin.source
            self.writer = writer
            outcomes = try await writer.outcomes(of: origin.reference)
            // Done suggests the finishing step, back in work an open one; a report alone keeps the status as it is
            // (the user, 2026-12-14: the status needn't always move).
            outcomeID = reopening ? outcomes.first(where: { !$0.isDone })?.id : marksDone ? outcomes.first(where: \.isDone)?.id : nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The people the item may go to, as the query is typed: a moment after the last key.
    private func findPeople() async {
        guard let writer, writer.canAssign else { return }
        if !personQuery.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        findingPeople = true
        defer { findingPeople = false }
        do {
            people = try await writer.assignees(of: reference, matching: personQuery)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func send() async {
        guard let writer else { return }
        sending = true
        errorMessage = nil
        defer { sending = false }
        let outcome = outcomes.first { $0.id == outcomeID }
        do {
            if hasComment || outcome != nil {
                try await writer.report(reference, comment: comment, outcome: outcome)
            }
            var done = outcome.map(name(of:))
            switch assignee {
            case .unchanged: break
            case .nobody:
                try await writer.assign(reference, to: nil)
                done = [done, String(localized: "unassigned")].compactMap { $0 }.joined(separator: ", ")
            case .person(let person):
                try await writer.assign(reference, to: person)
                done = [done, String(localized: "assigned to \(person.name)")].compactMap { $0 }.joined(separator: ", ")
            }
            workspace.record(TaskEntry(taskID: task.id, kind: .reported(tracker: writer.trackerName, outcome: done)))
            // The item is where the report put it, or kept: a status change still waiting to reach the tracker
            // would move it on after.
            if outcome != nil { workspace.statusChanges[task.id, default: 0] += 1 }
            // Done only as far as the report says so: an item sent on to review or back to work keeps the task open —
            // its agent may still have questions (the user, 2026-12-16: a task went done with @devops' questions open).
            if marksDone, outcome?.isDone ?? true { workspace.setStatus(.done, of: task, inTracker: false) }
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
