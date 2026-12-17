import Store
import TaskSources
import StudioArt
import SwiftUI

/// The project's tasks as columns by status. A card is dragged to another column to change its status,
/// and opened with a click.
struct TaskBoard: View {
    let workspace: TaskWorkspace
    /// Adds a task source to the project.
    var addSource: ((TaskSourceConfig.Kind) -> Void)?
    let open: (ProjectTask.ID) -> Void
    let newTask: () -> Void

    private static let columns: [TaskStatus] = [.queued, .review, .running, .waiting, .done]
    /// Done tasks leave after this many days without a change; 0 keeps them (Settings → Projects → Kanban).
    @AppStorage(KanbanSettings.keepsDoneDaysKey) private var keepsDoneDays = 0

    @AppStorage(KanbanSettings.pinnedSubtasksKey) private var pinnedData = Data()

    var body: some View {
        let pinned = KanbanSettings.pinnedSubtasks(in: pinnedData)
        let cards = workspace.tasks.filter {
            Self.columns.contains($0.status) && KanbanSettings.isShown($0, keepsDoneDays: keepsDoneDays, pinnedSubtasks: pinned)
                && workspace.isVisibleBeforeTrackerFilter($0)
        }
        let visible = cards.filter { task in workspace.trackerFilter.map { workspace.tracker(of: task) == $0 } ?? true }
        let columns = Dictionary(grouping: visible, by: \.status)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Kanban")
                    .font(.title3.weight(.semibold))
                Text("Drag a card to change its status")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                Spacer()
                TaskSourcesSyncLine(workspace: workspace, add: addSource)
                TrackerFilterMenu(workspace: workspace, cards: cards)
                Button("New Task", systemImage: "plus", action: newTask)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Self.columns, id: \.self) { status in
                        BoardColumn(status: status, tasks: (columns[status] ?? []).sorted { $0.createdAt > $1.createdAt }, workspace: workspace, open: open)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }


}

/// A local board preference. Agents never receive a tool for changing it.
struct SubtaskCardButton: View {
    let id: UUID
    @AppStorage(KanbanSettings.pinnedSubtasksKey) private var pinnedData = Data()

    var body: some View {
        let pinned = KanbanSettings.pinnedSubtasks(in: pinnedData).contains(id)
        Button(pinned ? "Hide from Kanban" : "Show on Kanban", systemImage: pinned ? "pin.slash" : "pin") {
            var ids = KanbanSettings.pinnedSubtasks(in: pinnedData)
            if pinned { ids.remove(id) } else { ids.insert(id) }
            if let data = try? JSONEncoder().encode(ids) { pinnedData = data }
        }
    }
}

/// One status: its cards, and the place a card is dropped onto.
private struct BoardColumn: View {
    let status: TaskStatus
    let tasks: [ProjectTask]
    let workspace: TaskWorkspace
    let open: (ProjectTask.ID) -> Void
    @State private var targeted = false
    @State private var renaming: ProjectTask?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                StatusDot(status: status)
                Text(status.title)
                    .font(.callout.weight(.semibold))
                Text(verbatim: "\(tasks.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(tasks) { task in
                        BoardCard(task: task, subtasks: workspace.subtasks(of: task.id), sources: workspace.project.taskSources,
                                  isWorking: workspace.isWorking(task.id), finished: workspace.finishedUnseen(task.id),
                                  news: workspace.trackerNews[task.id] ?? 0)
                            .onTapGesture { open(task.id) }
                            .draggable(task.id.uuidString) {
                                BoardCard(task: task, subtasks: [], sources: workspace.project.taskSources).frame(width: 220)
                            }
                            .contextMenu {
                                if task.parentID != nil { SubtaskCardButton(id: task.id) }
                                Button("Rename…") { renaming = task }
                                Menu("Status") {
                                    ForEach(TaskStatus.allCases, id: \.self) { status in
                                        Button(status.title) { workspace.setStatus(status, of: task) }
                                    }
                                }
                                Divider()
                                Button("Delete Task", role: .destructive) { workspace.remove(task) }
                            }
                    }
                }
                .padding(2)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(8)
        .frame(width: 240)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.quaternary.opacity(targeted ? 0.6 : 0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(targeted ? (status == .queued ? Color.secondary : status.color) : .clear, lineWidth: 1.5)
        }
        .dropDestination(for: String.self) { ids, _ in
            let moved = ids.compactMap(UUID.init(uuidString:)).compactMap(workspace.task).filter { $0.status != status }
            for task in moved { workspace.setStatus(status, of: task) }
            return !moved.isEmpty
        } isTargeted: { targeted = $0 }
        .renamingTask($renaming, in: workspace)
    }
}

/// A task on the board: its title, who has it and where it came from.
private struct BoardCard: View {
    let task: ProjectTask
    var subtasks: [ProjectTask] = []
    /// The project's task sources, which tell where the task came from.
    var sources: [TaskSourceConfig] = []
    /// An agent works on it now: its border breathes and it says so.
    var isWorking = false
    /// Its agent finished while it wasn't open: green until opened.
    var finished = false
    /// New comments in its tracker since it was last opened.
    var news = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isWorking || finished || news > 0 {
                HStack(spacing: 5) {
                    if isWorking || finished {
                        TaskActivityDot(status: task.status, isWorking: isWorking, finished: finished)
                        Text(isWorking ? "Working…" : "Finished — open to see")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isWorking ? StudioColor.accent : StudioColor.success)
                    }
                    if news > 0 {
                        if isWorking || finished { Spacer(minLength: 4) }
                        TrackerNewsBadge(count: news)
                    }
                }
            }
            Text(verbatim: task.title)
                .font(.callout.weight(.medium))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            // On one line when it fits the column; otherwise who has it, then where it came from, under it.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    assignee
                    Spacer(minLength: 4)
                    badges
                }
                VStack(alignment: .leading, spacing: 6) {
                    assignee
                    HStack(spacing: 6) { badges }
                }
            }
            .font(.caption)
        }
        .padding(10)
        .background {
            // The card's ground, tinted while an agent works on it or has finished unseen.
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            shape.fill(.background)
            shape.fill((finished && !isWorking ? StudioColor.success : StudioColor.accent).opacity(isWorking || finished ? 0.08 : 0))
        }
        .overlay {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            if isWorking {
                PulseBorder(color: StudioColor.accent, cornerRadius: 8)
            } else if finished {
                shape.strokeBorder(StudioColor.success.opacity(0.8), lineWidth: 1.5)
            } else if news > 0 {
                shape.strokeBorder(StudioColor.spark.opacity(0.8), lineWidth: 1.5)
            } else {
                shape.strokeBorder(StudioColor.hairline)
            }
        }
        .opacity(task.status == .done && !finished ? 0.6 : 1)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var assignee: some View {
        if let assignee = task.assignee {
            HStack(spacing: 6) {
                AgentAvatar(agentID: assignee, size: 16)
                Text(verbatim: "@\(assignee)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder private var badges: some View {
        if !subtasks.isEmpty {
            Label("\(subtasks.filter { $0.status == .done }.count)/\(subtasks.count)", systemImage: "list.bullet.indent")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
                .help("Subtasks done")
        }
        if let origin = TaskOrigin(task, sources: sources) {
            // The number before the state: a long state ("В разработке") gives way first.
            TaskOriginBadge(origin: origin).layoutPriority(1)
        }
        // Its state as the tracker names it, as the tracker's own list shows it.
        if let state = task.trackerState {
            Text(verbatim: state)
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .overlay(Capsule().strokeBorder(.quaternary))
                .foregroundStyle(.secondary)
                .help("The item's state in its tracker")
        }
    }
}

/// Whether the project's trackers were read: syncing, how many sources failed and why, or when, with Read Now.
/// Nothing when the project has no sources.
struct TaskSourcesSyncLine: View {
    let workspace: TaskWorkspace
    /// Adds a task source to the project; offered when it has an Atlassian MCP server but no Jira source.
    var add: ((TaskSourceConfig.Kind) -> Void)?

    var body: some View {
        let enabled = workspace.project.taskSources.filter(\.isEnabled)
        if let add, let jira = TaskSourceSync.suggestedJira(from: workspace.project.mcpServers, besides: workspace.project.taskSources),
           case .jira(let site, let email, _) = jira {
            // The server gives agents Jira; the board needs a source to bring its issues in as tasks.
            Button {
                add(jira)
            } label: {
                Label("Bring In Jira Issues Assigned to \(email)", systemImage: "checkmark.square.fill")
            }
            .controlSize(.small)
            .help(Text("Adds a Jira task source for \(site), with the Atlassian server’s account and token; its query can be changed in Edit Project."))
        }
        if !enabled.isEmpty {
            let failed = enabled.filter { workspace.sourceErrors[$0.id] != nil }
            HStack(spacing: 6) {
                if workspace.isSyncing {
                    ProgressView().controlSize(.mini)
                    Text("Reading the task sources…").font(.caption).foregroundStyle(.secondary)
                } else if let first = failed.first, let error = workspace.sourceErrors[first.id] {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                    Text("\(failed.count) of \(enabled.count) task sources can’t be read")
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .help(Text(verbatim: error))
                } else if let last = workspace.lastSync {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tertiary)
                    Text("Task sources read \(last, style: .relative) ago").font(.caption).foregroundStyle(.tertiary)
                }
                Button("Read Task Sources") { workspace.syncSources(now: true) }
                    .help("Refresh sources and restore deleted cards for open items that still match their filters.")
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .disabled(workspace.isSyncing)
            }
        }
    }
}

/// "2 new comments" from the task's tracker, until the task is opened.
struct TrackerNewsBadge: View {
    let count: Int
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "bubble.left.fill").imageScale(.small)
            Text(verbatim: compact ? "\(count)" : String(localized: "\(count) new comments")).monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(StudioColor.spark)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(StudioColor.spark.opacity(0.14), in: Capsule())
        .fixedSize()
        .help(Text("New comments in the tracker since you last opened the task"))
    }
}
