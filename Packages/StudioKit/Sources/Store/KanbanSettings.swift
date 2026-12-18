import Foundation

/// The Kanban — the project's tasks in columns by status — and how long done tasks stay on it (the user,
/// 2026-12-15). While a done task is on it, its tracker item is still read: comments come in and mark it, and
/// the item given back to the user, or reopened there, puts it back in the queue.
public enum KanbanSettings {
    public static let keepsDoneDaysKey = "KanbanKeepsDoneDays"
    /// The choices offered; 0 keeps done tasks for good.
    public static let offeredDays = [0, 1, 3, 7, 14, 30]
    /// How long a done task's item is read when done tasks stay for good.
    public static let watchesDoneAtMost: TimeInterval = 30 * 24 * 3600

    /// Days a done task stays on the Kanban after its last change; 0 for good.
    public static func keepsDoneDays(_ defaults: UserDefaults = .standard) -> Int {
        max(0, defaults.integer(forKey: keepsDoneDaysKey))
    }

    /// Follow the same tree as the sidebar, stopping at missing parents or malformed cycles.
    public static func root(of task: ProjectTask, lookup: (UUID) -> ProjectTask?) -> ProjectTask {
        var current = task
        var seen = Set<UUID>()
        while let id = current.parentID, seen.insert(current.id).inserted, let parent = lookup(id) {
            current = parent
        }
        return current
    }

    /// One sidebar row per root. A family can be running and waiting at the same time.
    public struct Family<Project> {
        public let project: Project
        public let task: ProjectTask
        public fileprivate(set) var running = false
        public fileprivate(set) var waiting = false
    }

    public static func families<Project>(
        _ active: [(project: Project, task: ProjectTask)], lookup: (Project, UUID) -> ProjectTask?
    ) -> [Family<Project>] {
        var rows: [Family<Project>] = []
        var indices: [UUID: Int] = [:]
        for (project, task) in active {
            let root = root(of: task) { lookup(project, $0) }
            let index = indices[root.id] ?? rows.count
            if index == rows.count {
                indices[root.id] = index
                rows.append(Family(project: project, task: root))
            }
            if task.status == .running { rows[index].running = true }
            if task.status == .waiting { rows[index].waiting = true }
        }
        return rows
    }

    public static func isShown(_ task: ProjectTask, keepsDoneDays days: Int, now: Date = .now) -> Bool {
        guard task.parentID == nil else { return false }
        return task.status != .done || days <= 0 || now.timeIntervalSince(task.updatedAt) < TimeInterval(days) * 24 * 3600
    }

    /// How long after its last change a done task's tracker item is still read.
    public static func watchesDone(_ defaults: UserDefaults = .standard) -> TimeInterval {
        let days = keepsDoneDays(defaults)
        return days > 0 ? TimeInterval(days) * 24 * 3600 : watchesDoneAtMost
    }
}
