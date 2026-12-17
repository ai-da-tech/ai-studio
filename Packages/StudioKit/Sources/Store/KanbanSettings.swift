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

    /// Only the user can opt a subtask into a separate card. Its parent and retention rules stay intact.
    public static let pinnedSubtasksKey = "KanbanPinnedSubtasks"

    public static func pinnedSubtasks(in data: Data) -> Set<UUID> {
        (try? JSONDecoder().decode(Set<UUID>.self, from: data)) ?? []
    }

    public static func isShown(_ task: ProjectTask, keepsDoneDays days: Int, pinnedSubtasks: Set<UUID> = [], now: Date = .now) -> Bool {
        guard task.parentID == nil || pinnedSubtasks.contains(task.id) else { return false }
        return task.status != .done || days <= 0 || now.timeIntervalSince(task.updatedAt) < TimeInterval(days) * 24 * 3600
    }

    /// How long after its last change a done task's tracker item is still read.
    public static func watchesDone(_ defaults: UserDefaults = .standard) -> TimeInterval {
        let days = keepsDoneDays(defaults)
        return days > 0 ? TimeInterval(days) * 24 * 3600 : watchesDoneAtMost
    }
}
