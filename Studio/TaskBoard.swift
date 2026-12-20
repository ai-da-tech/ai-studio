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

    @State private var query = ""
    @State private var grouped = false
    private struct SavedFilter: Codable, Identifiable {
        var id = UUID()
        let name: String
        let query: String
        let grouped: Bool
        let tracker: String?
    }
    @State private var saved: [SavedFilter] = []
    @State private var filterName = ""
    @State private var showingFilters = false
    private var filterKey: String { "kanban.filter." + workspace.project.id.uuidString }

    private static let columns: [TaskStatus] = [.queued, .review, .running, .waiting, .done]
    /// Done tasks leave after this many days without a change; 0 keeps them (Settings → Projects → Kanban).
    @AppStorage(KanbanSettings.keepsDoneDaysKey) private var keepsDoneDays = 0

    var body: some View {
        let activity = workspace.branchActivity
        let cards = workspace.tasks.filter {
            Self.columns.contains($0.status) && KanbanSettings.isShown($0, keepsDoneDays: keepsDoneDays)
                && workspace.isVisibleBeforeTrackerFilter($0)
        }
        let matches = cards.filter { task in
            query.isEmpty || task.title.localizedCaseInsensitiveContains(query)
                || (task.source.label ?? "").localizedCaseInsensitiveContains(query)
                || ("@" + (task.assignee ?? "")).localizedCaseInsensitiveContains(query)
        }
        let visible = matches.filter { task in workspace.trackerFilter.map { workspace.tracker(of: task) == $0 } ?? true }
        let columns = Dictionary(grouping: visible, by: \.status)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Kanban")
                    .font(.title3.weight(.semibold))
                ViewThatFits(in: .horizontal) {
                    Text("Drag a card to change its status").font(.callout).foregroundStyle(.tertiary).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }.layoutPriority(-1)
                Spacer()
                TaskSourcesSyncLine(workspace: workspace, add: addSource)
                TrackerFilterMenu(workspace: workspace, cards: matches)
                Button { showingFilters.toggle() } label: {
                    Image(systemName: query.isEmpty && !grouped ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .help("Filter and group tasks")
                .popover(isPresented: $showingFilters) {
                    VStack(alignment: .leading) {
                        TextField("Title, issue key or @agent", text: $query)
                        Toggle("Group by agent", isOn: $grouped)
                        HStack {
                            TextField("Filter name", text: $filterName)
                            Button("Save") {
                                let name = filterName.trimmingCharacters(in: .whitespacesAndNewlines)
                                saved.removeAll { $0.name == name }
                                saved.append(SavedFilter(name: name, query: query, grouped: grouped, tracker: workspace.trackerFilter))
                                persistFilters()
                                filterName = ""
                            }.disabled(filterName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if !saved.isEmpty {
                            ScrollView {
                                VStack {
                                    ForEach(saved) { filter in
                                        HStack {
                                            Button(filter.name) {
                                                query = filter.query
                                                grouped = filter.grouped
                                                workspace.trackerFilter = filter.tracker
                                                showingFilters = false
                                            }.buttonStyle(.link)
                                            Spacer()
                                            Button(role: .destructive) {
                                                saved.removeAll { $0.id == filter.id }
                                                persistFilters()
                                            } label: { Image(systemName: "trash") }.help("Delete filter")
                                        }
                                    }
                                }
                            }.frame(height: min(CGFloat(saved.count) * 32, 180))
                        }
                        Button("Reset") { query = ""; grouped = false; workspace.trackerFilter = nil }
                    }.frame(width: 240).padding()
                }
                Button("New Task", systemImage: "plus", action: newTask)
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            if !query.isEmpty {
                HStack {
                    Text(verbatim: query).lineLimit(1)
                    Text(verbatim: visible.count.formatted())
                    Button { query = "" } label: { Image(systemName: "xmark.circle") }
                        .help("Clear filter")
                }.padding(.horizontal, 16).padding(.bottom, 8)
            }
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Self.columns, id: \.self) { status in
                        BoardColumn(status: status, grouped: grouped, tasks: (columns[status] ?? []).sorted { $0.createdAt > $1.createdAt }, workspace: workspace, activity: activity, open: open)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: filterKey, initial: true) {
            filterName = ""
            saved = UserDefaults.standard.data(forKey: filterKey + ".saved").flatMap {
                try? JSONDecoder().decode([SavedFilter].self, from: $0)
            } ?? []
            query = UserDefaults.standard.string(forKey: filterKey) ?? ""
            grouped = UserDefaults.standard.bool(forKey: filterKey + ".grouped")
        }
        .onChange(of: query) { UserDefaults.standard.set(query, forKey: filterKey) }
        .onChange(of: grouped) { UserDefaults.standard.set(grouped, forKey: filterKey + ".grouped") }
    }

    private func persistFilters() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: filterKey + ".saved")
        }
    }
}

/// One status: its cards, and the place a card is dropped onto.
private struct BoardColumn: View {
    let status: TaskStatus
    let grouped: Bool
    let tasks: [ProjectTask]
    let workspace: TaskWorkspace
    let activity: [UUID: KanbanSettings.Activity]
    let open: (ProjectTask.ID) -> Void
    @State private var targeted = false
    @State private var renaming: ProjectTask?

    private func cards(_ tasks: [ProjectTask]) -> some View {
        ForEach(tasks) { task in
            BoardCard(task: task, subtasks: workspace.subtasks(of: task.id), sources: workspace.project.taskSources,
                      activity: activity[task.id] ?? .init())
                .onTapGesture { open(task.id) }
                .draggable(task.id.uuidString) {
                    BoardCard(task: task, subtasks: [], sources: workspace.project.taskSources).frame(width: 220)
                }
                .contextMenu {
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
                    if grouped {
                        let groups = Dictionary(grouping: tasks) { $0.assignee ?? "" }
                        ForEach(groups.keys.sorted(), id: \.self) { name in
                            HStack {
                                if name.isEmpty { Text("Unassigned") } else { Text(verbatim: "@" + name) }
                                Spacer()
                                Text(verbatim: (groups[name]?.count ?? 0).formatted())
                            }.font(.caption).foregroundStyle(.secondary)
                            cards(groups[name] ?? [])
                        }
                    } else { cards(tasks) }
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
    var activity = KanbanSettings.Activity()
    private var isWorking: Bool { activity.working }
    private var finished: Bool { activity.finished }
    private var news: Int { activity.news }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isWorking || finished || news > 0 || activity.waiting {
                HStack(spacing: 5) {
                    if isWorking || finished {
                        TaskActivityDot(status: task.status, isWorking: isWorking, finished: finished)
                        Text(isWorking ? "Working…" : "Finished — open to see")
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isWorking ? StudioColor.accent : StudioColor.success)
                    }
                    if activity.waiting {
                        Image(systemName: "hand.raised.fill").foregroundStyle(StudioColor.waiting).help("Waits for you")
                    }
                    if news > 0 {
                        if isWorking || finished { Spacer(minLength: 4) }
                        TrackerNewsBadge(count: news, compact: isWorking || finished)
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
                Button("Read Task Sources", systemImage: "arrow.clockwise") { workspace.syncSources(now: true) }
                    .help("Refresh sources and restore deleted cards for open items that still match their filters.")
                    .controlSize(.small)
                    .buttonStyle(.glass)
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
