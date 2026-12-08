import Store
import StudioArt
import SwiftUI

/// The project's tasks as columns by status. A card is dragged to another column to change its status,
/// and opened with a click.
struct TaskBoard: View {
    let workspace: TaskWorkspace
    let open: (ProjectTask.ID) -> Void
    let newTask: () -> Void

    private static let columns: [TaskStatus] = [.queued, .running, .waiting, .review, .done]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Board")
                    .font(.title3.weight(.semibold))
                Text("Drag a card to change its status")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                Spacer()
                TaskSourcesSyncLine(workspace: workspace)
                Button("New Task", systemImage: "plus", action: newTask)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Self.columns, id: \.self) { status in
                        BoardColumn(status: status, tasks: tasks(in: status), workspace: workspace, open: open)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Newest first, so what was just added or moved stays in sight.
    private func tasks(in status: TaskStatus) -> [ProjectTask] {
        workspace.tasks.filter { $0.status == status }.sorted { $0.createdAt > $1.createdAt }
    }
}

/// One status: its cards, and the place a card is dropped onto.
private struct BoardColumn: View {
    let status: TaskStatus
    let tasks: [ProjectTask]
    let workspace: TaskWorkspace
    let open: (ProjectTask.ID) -> Void
    @State private var targeted = false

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
                        BoardCard(task: task, subtasks: workspace.subtasks(of: task.id))
                            .onTapGesture { open(task.id) }
                            .draggable(task.id.uuidString) {
                                BoardCard(task: task, subtasks: []).frame(width: 220)
                            }
                            .contextMenu {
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
    }
}

/// A task on the board: its title, who has it and where it came from.
private struct BoardCard: View {
    let task: ProjectTask
    var subtasks: [ProjectTask] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: task.title)
                .font(.callout.weight(.medium))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if let assignee = task.assignee {
                    AgentAvatar(agentID: assignee, size: 16)
                    Text(verbatim: "@\(assignee)")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if !subtasks.isEmpty {
                    Label("\(subtasks.filter { $0.status == .done }.count)/\(subtasks.count)", systemImage: "list.bullet.indent")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .help("Subtasks done")
                }
                if let label = task.source.label {
                    Text(verbatim: label)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption)
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioColor.hairline))
        .opacity(task.status == .done ? 0.6 : 1)
        .contentShape(Rectangle())
    }
}

/// Whether the project's trackers were read: syncing, how many sources failed and why, or when, with Read Now.
/// Nothing when the project has no sources.
struct TaskSourcesSyncLine: View {
    let workspace: TaskWorkspace

    var body: some View {
        let enabled = workspace.project.taskSources.filter(\.isEnabled)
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
                Button("Read Now") { workspace.syncSources() }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .disabled(workspace.isSyncing)
            }
        }
    }
}
