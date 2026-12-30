import TaskSources
import Store
import SwiftUI

struct TaskConnections: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @State private var links: [TaskStore.Dependency] = []
    @SceneStorage("taskPanel.dependenciesExpanded") private var expanded = false
    @State private var query = ""
    @State private var failure: String?
    @State private var showingDiff = false
    @State private var memory = false

    var body: some View {
        Button("Project memory", systemImage: "books.vertical") { memory = true }
            .buttonStyle(.link)
            .sheet(isPresented: $memory) { TaskKnowledgeSheet(task: task, workspace: workspace) }
        if let origin = TaskOrigin(task, sources: workspace.project.taskSources) {
            TrackerComparison(workspace: workspace, task: task, origin: origin)
        }
        let required = links.filter { $0.task == task.id }
        if !required.isEmpty {
            let completed = required.count { workspace.task($0.prerequisite)?.status == .done }
            ProgressView(value: Double(completed), total: Double(required.count)) {
                Text("Prerequisites completed")
            } currentValueLabel: {
                Text(verbatim: "\(completed)/\(required.count)").monospacedDigit()
            }
        }
        DisclosureGroup("Task dependencies", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let failure { Text(verbatim: failure).foregroundStyle(.red) }
                ForEach(links, id: \.self) { link in
                    let incoming = link.task == task.id
                    let otherID = incoming ? link.prerequisite : link.task
                    if let other = workspace.task(otherID) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(incoming ? "Depends on" : "Required by").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Circle().fill(other.status.color).frame(width: 8, height: 8).help(other.status.title)
                                Button {
                                    NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: otherID)
                                } label: { Text(verbatim: other.title).fixedSize(horizontal: false, vertical: true) }
                                .buttonStyle(.link)
                                Spacer()
                                Button { change { try $0.unlink(link) } } label: { Image(systemName: "minus.circle") }
                                    .help("Remove dependency").buttonStyle(.borderless)
                            }
                        }
                    }
                }
                TextField("Find a prerequisite", text: $query)
                if !query.isEmpty {
                    let existing = Set(links.map(\.prerequisite))
                    let matches = workspace.tasks.filter { item in
                        item.id != task.id && !existing.contains(item.id) &&
                        (item.title.localizedCaseInsensitiveContains(query) || (item.source.label ?? "").localizedCaseInsensitiveContains(query))
                    }
                    ForEach(matches.prefix(10)) { item in
                        Button {
                            change { try $0.link(task.id, after: item.id) }
                            if failure == nil { query = "" }
                        } label: { Label(item.title, systemImage: "plus.circle") }.buttonStyle(.link)
                    }
                }
            }
        }
        .onChange(of: task.id, initial: true) { links = []; change { _ in } }
        .onChange(of: expanded) { if expanded { change { _ in } } }
        if let entries = workspace.entries[task.id] {
            if entries.contains(where: { if case .checkpoint = $0.kind { true } else { false } }) {
                Button("Review task changes", systemImage: "doc.text.magnifyingglass") { showingDiff = true }
                    .buttonStyle(.link)
                    .sheet(isPresented: $showingDiff) { TaskPatch(workspace: workspace, task: task) }
            }
            let publications = entries.filter { if case .published = $0.kind { true } else { false } }
            ForEach(publications) { entry in
                if case let .published(branch, commit, url) = entry.kind {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(branch, systemImage: "arrow.triangle.branch")
                        Text(verbatim: commit).font(.caption.monospaced()).textSelection(.enabled)
                        if let url, ["https", "http"].contains(url.scheme) { Link("Open pull request", destination: url) }
                    }
                }
            }
        }
    }

    private func change(_ update: (TaskStore) throws -> Void) {
        guard let store = workspace.store else { failure = String(localized: "Task history is unavailable."); return }
        do {
            try update(store)
            links = try store.dependencies(of: task.id)
            failure = nil
        } catch DependencyFailure.cycle {
            failure = String(localized: "This would create a circular dependency.")
        } catch { failure = error.localizedDescription }
    }
}

private struct TaskPatch: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @Environment(\.dismiss) private var dismiss
    @State private var patch: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(verbatim: task.title).font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Working tree since the first checkpoint. Includes edits made outside this task.")
                .font(.caption).foregroundStyle(.secondary)
            if loading { ProgressView() }
            else if let patch, !patch.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: patch).font(.body.monospaced()).textSelection(.enabled).fixedSize()
                }
            } else { Text("No diff available for this checkpoint.") }
            Spacer(minLength: 0)
        }.padding().frame(minWidth: 500, idealWidth: 780, minHeight: 320, idealHeight: 540)
        .task {
            patch = await workspace.taskDiff(task.id)
            loading = false
        }
    }
}

private struct TrackerComparison: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    let origin: TaskOrigin
    @State private var reporting = false
    @State private var pending: Pending?

    private struct Pending {
        let snapshot: ProjectTask
        let change: Change
    }

    private enum Change: Identifiable {
        case title(String), details(String), status(TaskStatus)
        var id: String { String(describing: self) }
    }

    private var mapped: TaskStatus? {
        guard let source = workspace.origin(of: task)?.source, let state = task.trackerState else { return nil }
        let settings = TrackerSyncSettings.load(for: source.id)
        return TrackerSyncSettings.statuses.first { status in
            guard let name = settings.states[status], !name.isEmpty else { return false }
            return name.caseInsensitiveCompare(state) == .orderedSame
        }
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Local status") { Text(task.status.title) }
                if let state = task.trackerState {
                    LabeledContent("Tracker status") { Text(verbatim: state).textSelection(.enabled) }
                }
                if let status = mapped, status != task.status {
                    Button("Use tracker status") { pending = Pending(snapshot: task, change: .status(status)) }
                        .disabled(workspace.isWorking(task.id))
                }
                if let title = task.trackerTitle, title != task.title {
                    comparison("Title", local: task.title, remote: title, change: .title(title))
                }
                if let details = task.trackerDetails, details != task.details {
                    comparison("Description", local: task.details, remote: details, change: .details(details))
                }
                Button("Read Task Sources") { workspace.syncSources(now: true) }.disabled(workspace.isSyncing)
                if workspace.canReport(task) {
                    Button("Reply or change tracker status…") { reporting = true }
                }
                if let url = task.source.url, ["http", "https"].contains(url.scheme) {
                    Link("Open in tracker", destination: url)
                }
                if let failure = workspace.errorMessage { Text(verbatim: failure).foregroundStyle(.red) }
            }
            .buttonStyle(.link)
        } label: {
            Label([origin.tracker, origin.kind].filter { !$0.isEmpty }.joined(separator: " · "),
                  systemImage: "arrow.triangle.2.circlepath")
                .help(Text(verbatim: origin.help))
        }
        .sheet(isPresented: $reporting) {
            ReportSheet(task: task, workspace: workspace, marksDone: false, selection: "") {
                reporting = false
            }
        }
        .alert("Apply the tracker value locally?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { proposal in
            Button("Apply") {
                guard let current = workspace.task(task.id), current == proposal.snapshot else {
                    workspace.errorMessage = String(localized: "Task changed. Review the current values and try again.")
                    return
                }
                switch proposal.change {
                case .title(let title): workspace.rename(current, to: title, details: current.details)
                case .details(let details): workspace.rename(current, to: current.title, details: details)
                case .status(let status): workspace.setStatus(status, of: current, inTracker: false)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { proposal in
            if case .status(.done) = proposal.change {
                Text("Completing this task can stop agents and close subtasks.")
            } else {
                Text("This replaces the local value. The tracker will not be changed.")
            }
        }
    }

    private func comparison(_ field: LocalizedStringKey, local: String, remote: String, change: Change) -> some View {
        DisclosureGroup(field) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Local").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: local).textSelection(.enabled)
                Text(verbatim: origin.tracker).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: remote).textSelection(.enabled)
                Button("Use tracker value") { pending = Pending(snapshot: task, change: change) }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
}
