import Environments
import Store
import SwiftUI

struct TaskJournalView: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @Environment(\.dismiss) private var dismiss
    @State private var journals: [TaskJournal] = []
    @State private var selected: UUID?
    @State private var agent: String?
    private var filtered: [TaskJournal] { journals.filter { agent == nil || $0.agent == agent } }
    @State private var problem: String?
    @State private var files: [Change] = []
    @State private var inspect: Change?
    @State private var loading = false

    struct Change: Identifiable {
        let folder: String
        let path: String
        let before: String
        let after: String
        var id: String { folder + "\0" + path }
    }

    private var current: TaskJournal? { journals.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Task journal").font(.title2.bold())
                Spacer()
                Picker("Agent", selection: $agent) {
                    Text("All agents").tag(String?.none)
                    ForEach(Set(journals.map(\.agent)).sorted(), id: \.self) { name in
                        Text(verbatim: "@" + name).tag(Optional(name))
                    }
                }.frame(maxWidth: 250)
                .onChange(of: agent) { selected = filtered.first?.id }
                Button("Refresh") { reload() }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let problem { Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled) }
            if journals.isEmpty {
                ContentUnavailableView("No saved turns yet", systemImage: "clock")
            } else {
                HStack(spacing: 12) {
                    List(filtered, selection: $selected) { item in
                        VStack(alignment: .leading) {
                            Text(verbatim: "@" + item.agent)
                            Text(item.started, format: .dateTime.day().month().hour().minute().second()).font(.caption)
                            switch item.outcome {
                            case .pending: Text("Last checkpoint")
                            case .interrupted: Text("Interrupted").foregroundStyle(.orange)
                            case .answered: Text("Answered")
                            }
                        }.tag(item.id)
                    }.frame(width: 216)
                    if let current { details(current) }
                }
            }
        }
        .padding(20).frame(minWidth: 760, minHeight: 490)
        .onAppear { reload() }
        .task(id: current) { await loadFiles() }
        .sheet(item: $inspect) { file in
            TurnFileView(workspace: workspace, taskID: task.id, file: file)
        }
    }

    private func reload() {
        do {
            journals = try workspace.store?.journals(for: task.id, count: 100) ?? []
            if let agent, !journals.contains(where: { $0.agent == agent }) { self.agent = nil }
            if !filtered.contains(where: { $0.id == selected }) { selected = filtered.first?.id }
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    private func loadFiles() async {
        files = []
        guard let item = current else { loading = false; return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let host = ProjectHosts.host(for: workspace.project)
        var found: [Change] = []
        do {
            for folder in item.before.keys.sorted() {
                guard let before = item.before[folder], let after = item.after[folder], before != after else { continue }
                let paths = try await Checkpoints.paths(from: before, to: after, in: folder, on: host)
                try Task.checkCancellation()
                found += paths.map { Change(folder: folder, path: $0, before: before, after: after) }
            }
            if !Task.isCancelled { files = found }
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    private func checkLabel(_ state: TaskJournal.CheckState) -> Text {
        switch state {
        case .missing: Text("No recorded result")
        case .passed: Text("Passed")
        case .failed: Text("Failed")
        }
    }

    private func details(_ item: TaskJournal) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Recorded steps").font(.headline)
                if let results = item.verification {
                    LabeledContent("Last build after edit") { checkLabel(results.build) }
                    LabeledContent("Last test run after edit") { checkLabel(results.tests) }
                }
                let checks = item.steps.compactMap(\.check)
                if !checks.isEmpty {
                    LabeledContent("Verification commands", value: checks.count.formatted())
                    LabeledContent("Failed checks", value: item.steps.count { $0.check != nil && !$0.succeeded }.formatted())
                }
                ForEach(Array(item.steps.enumerated()), id: \.offset) { _, step in
                    Label {
                        Text(verbatim: step.check ?? step.tool)
                    } icon: {
                        Image(systemName: step.succeeded ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(step.succeeded ? Color.green : .orange)
                    }
                }
                if !item.changedFiles.isEmpty {
                    Text(verbatim: item.changedFiles.sorted().joined(separator: "\n")).textSelection(.enabled)
                }
                Divider()
                Text("File changes during this turn").font(.headline)
                Text("Includes changes made by others in the same working copy. Review the diff before restoring.")
                    .font(.caption).foregroundStyle(.secondary)
                if loading { ProgressView() }
                else if item.after.isEmpty { Text("No final file snapshot").foregroundStyle(.secondary) }
                else if files.isEmpty { Text("No changes") }
                ForEach(files) { file in
                    Button { inspect = file } label: {
                        Text(verbatim: (file.folder as NSString).lastPathComponent + "/" + file.path)
                    }.buttonStyle(.link)
                }
                Divider()
                Button("Prepare verification") { prepare(item, verify: true) }
                Button("Prepare continuation") { prepare(item, verify: false) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func prepare(_ item: TaskJournal, verify: Bool) {
        let session = workspace.session(for: task)
        let instruction = verify
            ? String(localized: "Compare the result with the original request. Check the diff, run relevant builds and tests, and report any gaps.")
            : String(localized: "Check what already succeeded. Continue from the last verified step without repeating completed actions.")
        let history = workspace.entries[task.id] ?? []
        let request: String
        if let entry = history.first(where: { $0.id == item.id }), case .turn(_, let prompt, _, _, _, _) = entry.kind {
            request = prompt
        } else if item.id == journals.first?.id, let draft = try? workspace.store?.interruptedDraft(for: task.id) {
            request = draft.text
            for file in draft.files where !session.draftFiles.contains(file) { session.draftFiles.append(file) }
        } else { request = task.title }
        let text = [instruction, request, item.summary].joined(separator: "\n\n")
        if !session.draft.contains(text) {
            session.draft = [session.draft, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        dismiss()
    }
}

private struct TurnFileView: View {
    let workspace: TaskWorkspace
    let taskID: UUID
    let file: TaskJournalView.Change
    @Environment(\.dismiss) private var dismiss
    @State private var patch: String?
    @State private var error: String?
    @State private var confirming = false
    @State private var busy = false
    private var active: Bool { workspace.sessions.values.contains { $0.canStop } }

    var body: some View {
        VStack(alignment: .leading) {
            Text(verbatim: file.path).font(.headline)
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: patch ?? "").font(.body.monospaced()).textSelection(.enabled)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            if active { Text("Wait for running tasks before restoring files.") }
            HStack {
                Button("Restore this file…", role: .destructive) { confirming = true }
                    .disabled(patch?.isEmpty != false || busy || active)
                Spacer()
                Button("Close") { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: 710, height: 480)
        .task {
            do {
                patch = try await Checkpoints.patch(file.path, from: file.before, to: file.after, in: file.folder,
                                                    on: ProjectHosts.host(for: workspace.project))
            } catch { self.error = error.localizedDescription }
        }
        .confirmationDialog("Restore the selected file to its state before this turn?", isPresented: $confirming) {
            Button("Restore", role: .destructive) {
                guard !active, workspace.folders(for: taskID).contains(file.folder) else {
                    error = String(localized: "The working copy is unavailable or busy.")
                    return
                }
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await Checkpoints.restoreFile(file.path, from: file.before, matching: file.after,
                                                          in: file.folder, on: ProjectHosts.host(for: workspace.project))
                        workspace.changes.refresh()
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        } message: { Text("A file created during this turn will be removed. The Git index will not change.") }
    }
}

struct ParallelTaskNotice: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @State private var confirm = false
    @State private var previous: TaskJournal?

    var body: some View {
        // Enabling worktrees applies only to future launches. Compare the actual checkout paths.
        let roots = ProjectHosts.folders(of: workspace.project)
        let own = workspace.entries[task.id]?.worktree?.folders ?? [:]
        let peers = workspace.sessions.filter { id, session in
            guard id != task.id, session.canStop else { return false }
            let other = workspace.entries[id]?.worktree?.folders ?? [:]
            return TaskJournal.sharesCheckout(roots: roots, first: own, second: other)
        }
        if !peers.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Label("Parallel tasks share this working copy", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                if let journal = workspace.sessions[task.id]?.journal ?? previous {
                    ForEach(peers.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                        if let other = peers[id]?.journal {
                            let shared = journal.conflicts(with: other)
                            if !shared.isEmpty {
                                Text(verbatim: (workspace.task(id)?.title ?? other.agent) + " · " + shared.sorted().joined(separator: ", "))
                                    .font(.caption).textSelection(.enabled)
                            }
                        }
                    }
                }
                if workspace.project.worktrees {
                    Text("Existing runs stay in their current folders. New task runs use separate working copies.")
                        .font(.caption)
                } else {
                    Button("Use separate Git worktrees…") { confirm = true }.buttonStyle(.link)
                        .confirmationDialog("Use a separate Git worktree for each task?", isPresented: $confirm) {
                            Button("Enable") { workspace.changeProject { $0.worktrees = true } }
                        } message: { Text("Existing runs stay in their current folders. New task runs use separate working copies.") }
                }
            }
            .task(id: task.id) {
                guard let store = workspace.store, workspace.sessions[task.id]?.journal == nil else { return }
                let id = task.id
                let latest = await Task.detached(priority: .utility) { try? store.journals(for: id, count: 1).first }.value
                if !Task.isCancelled { previous = latest }
            }
        }
    }
}
