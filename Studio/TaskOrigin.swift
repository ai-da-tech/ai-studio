import Store
import StudioArt
import SwiftUI

/// Where a task came from, at a glance: the tracker by its colour, what kind of item by the shape — an issue,
/// a merge or pull request, a failing pipeline — and the repository's short name before the item's number.
struct TaskOrigin {
    let symbol: String
    let color: Color
    /// The tracker by name — GitLab, GitHub, Jira, Linear — so the tag needs no legend.
    let tracker: String
    /// What the item is, in a word: Issue, MR, PR, CI.
    let kind: String
    /// `shine !7318`: the repository's last name and the item's number.
    let label: String
    /// `!7318`: the item's number alone, for the sidebar, where the title needs the room (the check of 2026-12-15).
    let number: String
    /// `GitLab merge request base/lime/lime-shine/shine!7318`.
    let help: String

    init?(_ task: ProjectTask, sources: [TaskSourceConfig]) {
        guard case .item(let sourceID, let reference, _) = task.source, let number = task.source.label else { return nil }
        let sourceKind = sources.first { $0.id == sourceID }?.kind
        let path = reference.lastIndex(where: { $0 == "#" || $0 == "!" }).map { String(reference[..<$0]) } ?? ""
        let repository = path.split(separator: "/").last.map(String.init) ?? ""
        self.number = number
        label = number == "CI" || repository.isEmpty ? [repository, number].filter { !$0.isEmpty }.joined(separator: " ") : "\(repository) \(number)"
        switch sourceKind {
        case .githubIssues?:
            (symbol, tracker, kind, color, help) = ("smallcircle.filled.circle", "GitHub", String(localized: "Issue"), Self.github, String(localized: "GitHub issue \(reference)"))
        case .githubPullRequests?:
            (symbol, tracker, kind, color, help) = ("arrow.triangle.pull", "GitHub", "PR", Self.github, String(localized: "GitHub pull request \(reference)"))
        case .githubFailingCI?:
            (symbol, tracker, kind, color, help) = ("xmark.octagon.fill", "GitHub", "CI", Self.github, String(localized: "Failing GitHub Actions in \(path)"))
        case .gitlabIssues?:
            (symbol, tracker, kind, color, help) = ("smallcircle.filled.circle", "GitLab", String(localized: "Issue"), Self.gitlab, String(localized: "GitLab issue \(reference)"))
        case .gitlabMergeRequests?:
            (symbol, tracker, kind, color, help) = ("arrow.triangle.pull", "GitLab", "MR", Self.gitlab, String(localized: "GitLab merge request \(reference)"))
        case .jira?:
            (symbol, tracker, kind, color, help) = ("checkmark.square.fill", "Jira", "", Self.jira, String(localized: "Jira issue \(reference)"))
        case .linear?:
            (symbol, tracker, kind, color, help) = ("circle.dashed.inset.filled", "Linear", "", Self.linear, String(localized: "Linear issue \(reference)"))
        case .githubProject?:
            (symbol, tracker, kind, color, help) = ("rectangle.split.3x1", "GitHub", String(localized: "Project"), Self.github, String(localized: "GitHub project item \(reference)"))
        case .youTrack?:
            (symbol, tracker, kind, color, help) = ("checkmark.circle.fill", "YouTrack", "", Self.youTrack, String(localized: "YouTrack issue \(reference)"))
        case .openProject?:
            (symbol, tracker, kind, color, help) = ("square.stack.3d.up.fill", "OpenProject", "", Self.openProject, String(localized: "OpenProject work package \(reference)"))
        case .redmine?:
            (symbol, tracker, kind, color, help) = ("ladybug.fill", "Redmine", "", Self.redmine, String(localized: "Redmine issue \(reference)"))
        case nil:
            (symbol, tracker, kind, color, help) = ("link", "", "", .secondary, reference)
        }
    }

    // The trackers' own colours, so a glance tells them apart.
    static let gitlab = Color(red: 0.99, green: 0.43, blue: 0.15)
    static let github = Color(white: 0.62)
    static let jira = Color(red: 0.15, green: 0.52, blue: 1.0)
    static let linear = Color(red: 0.37, green: 0.42, blue: 0.82)
    static let youTrack = Color(red: 0.85, green: 0.25, blue: 0.75)
    static let openProject = Color(red: 0.10, green: 0.55, blue: 0.85)
    static let redmine = Color(red: 0.75, green: 0.12, blue: 0.15)
}

/// The origin as a row shows it: a tag in the tracker's colour naming it and the kind of item — "GitLab MR",
/// "Jira" — then `shine !7318`.
struct TaskOriginBadge: View {
    let origin: TaskOrigin
    /// Only the mark and the item's number, where a heading above already names the tracker, as the sidebar's groups
    /// do; the repository is in its help.
    var compact = false

    var body: some View {
        HStack(spacing: 4) {
            if !origin.tracker.isEmpty, !compact {
                HStack(spacing: 3) {
                    Image(systemName: origin.symbol)
                    Text(verbatim: [origin.tracker, origin.kind].filter { !$0.isEmpty }.joined(separator: " "))
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(origin.color)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(origin.color.opacity(0.15), in: Capsule())
                .fixedSize()
            } else {
                Image(systemName: origin.symbol)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(origin.color)
            }
            Text(verbatim: compact ? origin.number : origin.label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(Text(verbatim: origin.help))
    }
}

extension TaskWorkspace {
    /// The tracker a task came from by name, its top task's for a subtask; "" for a task made in AI Studio.
    func tracker(of task: ProjectTask) -> String {
        var root = task
        // Depth is capped so a cycle in old data can't run away.
        for _ in 0..<8 { guard let parent = root.parentID.flatMap(self.task) else { break }; root = parent }
        return TaskOrigin(root, sources: project.taskSources)?.tracker ?? ""
    }

    /// Whether the board and the sidebar show the task: not from a source that is turned off, and of the chosen
    /// tracker.
    func isShown(_ task: ProjectTask) -> Bool {
        isVisibleBeforeTrackerFilter(task, sidebar: true) && (trackerFilter.map { tracker(of: task) == $0 } ?? true)
    }

    func isVisibleBeforeTrackerFilter(_ task: ProjectTask, sidebar: Bool = false) -> Bool {
        // Done a day ago or more: out of the way, unless it's the one open.
        if sidebar, task.status == .done, task.updatedAt < Date.now.addingTimeInterval(-Self.doneStaysFor), shownTask != task.id { return false }
        // Nothing happened on it for two weeks (the user, 2026-12-14): out of view, kept in the store — unless an agent
        // works on it, its tracker has news for it, or it is the one open.
        if sidebar, task.updatedAt < Date.now.addingTimeInterval(-Self.staleAfter), shownTask != task.id, !isWorking(task.id), trackerNews[task.id] == nil {
            return false
        }
        // Cancelled in its tracker before such tasks were taken away: hidden at once.
        if task.status == .done, SourceItem.namesCancelling(task.trackerState), shownTask != task.id { return false }
        var root = task
        for _ in 0..<8 { guard let parent = root.parentID.flatMap(self.task) else { break }; root = parent }
        if case .item(let sourceID, _, _) = root.source, project.taskSources.first(where: { $0.id == sourceID })?.isEnabled == false {
            return false
        }
        return true
    }

    /// How long a done task stays in the sidebar: a day.
    static let doneStaysFor: TimeInterval = 24 * 60 * 60
    /// How long a task untouched stays in view: two weeks.
    static let staleAfter: TimeInterval = 14 * 24 * 60 * 60

    /// The trackers the tasks came from, with how many each, AI Studio's own last.
    func trackerCounts(for tasks: [ProjectTask]) -> [(tracker: String, count: Int)] {
        let counts = Dictionary(grouping: tasks, by: tracker(of:)).mapValues(\.count)
        return counts.keys.sorted { ($0.isEmpty ? 1 : 0, $0) < ($1.isEmpty ? 1 : 0, $1) }.map { ($0, counts[$0] ?? 0) }
    }
}

/// Shows the tasks of one tracker only — GitLab, Jira — or all of them; the board and the sidebar both follow it.
struct TrackerFilterMenu: View {
    @Bindable var workspace: TaskWorkspace
    let cards: [ProjectTask]

    var body: some View {
        let counts = workspace.trackerCounts(for: cards)
        if counts.count > 1 || workspace.trackerFilter != nil {
            Picker(selection: $workspace.trackerFilter) {
                Text("All Tasks (\(cards.count))").tag(String?.none)
                Divider()
                ForEach(counts, id: \.tracker) { entry in
                    Text(verbatim: "\(entry.tracker.isEmpty ? String(localized: "AI Studio") : entry.tracker) (\(entry.count))")
                        .tag(String?.some(entry.tracker))
                }
            } label: {
                Label("Tracker", systemImage: "line.3.horizontal.decrease")
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .help(Text("Show the tasks of one tracker only"))
        }
    }
}
