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

    /// Both views receive the store's newest-first order. Reading a task never changes membership.
    public static func boardRoots(_ tasks: [ProjectTask], keepsDoneDays: Int, now: Date = .now,
                                  visible: (ProjectTask) -> Bool) -> [ProjectTask] {
        tasks.filter { isShown($0, keepsDoneDays: keepsDoneDays, now: now) && visible($0) }
    }

    /// Filter before grouping so counts and sections reflect only open roots. Children keep their own status.
    public static func sidebarRoots(_ roots: [ProjectTask], matchesTracker: (ProjectTask) -> Bool) -> [ProjectTask] {
        roots.filter { $0.status != .done && matchesTracker($0) }
    }

    /// Highlight the task itself unless a collapsed ancestor hides it.
    public static func sidebarSelection(_ task: ProjectTask, expanded: Set<UUID>,
                                        lookup: (UUID) -> ProjectTask?) -> UUID {
        var current = task
        var selected = task.id
        var seen = Set<UUID>()
        while let id = current.parentID, seen.insert(current.id).inserted, let parent = lookup(id) {
            if !expanded.contains(id) { selected = id }
            current = parent
        }
        return selected
    }

    /// Traverse expanded branches in display order. A nil selection expands the whole tree.
    public static func rows(_ roots: [ProjectTask], expanded: Set<UUID>?, children: (UUID) -> [ProjectTask])
        -> [(task: ProjectTask, depth: Int)] {
        var seen = Set<UUID>()
        var result: [(task: ProjectTask, depth: Int)] = []
        var stack = roots.reversed().map { ($0, 0) }
        while let (task, depth) = stack.popLast() {
            guard seen.insert(task.id).inserted else { continue }
            result.append((task, depth))
            if expanded?.contains(task.id) != false {
                stack.append(contentsOf: children(task.id).reversed().map { ($0, depth + 1) })
            }
        }
        return result
    }

    /// A signal belongs to its original task. Its ancestors show it until that task is read.
    public struct Activity: Sendable, Equatable {
        public enum Indicator: Sendable, Equatable {
            case approval(String), working, failed, finished, status(TaskStatus)
        }

        public var working: Bool
        public var waiting: Bool
        public var finished: Bool
        public var news: Int
        public var approval: String?
        public var failed: Bool

        public init(working: Bool = false, waiting: Bool = false, finished: Bool = false, news: Int = 0,
                    approval: String? = nil, failed: Bool = false) {
            self.working = working
            self.waiting = waiting
            self.finished = finished
            self.news = news
            self.approval = approval
            self.failed = failed
        }

        public func indicator(for status: TaskStatus) -> Indicator {
            if let approval { return .approval(approval) }
            if working || status == .running { return .working }
            if failed && status == .waiting { return .failed }
            if status == .done { return .status(.done) }
            if finished || status == .waiting { return .finished }
            return .status(status)
        }
    }

    /// Fold each branch from the leaves up, visiting each task once even for very deep trees.
    public static func activity(_ tasks: [ProjectTask], direct: (ProjectTask) -> Activity) -> [UUID: Activity] {
        var pending: [UUID: Int] = [:]
        var parents: [UUID: UUID] = [:]
        var result: [UUID: Activity] = [:]
        for task in tasks {
            if let parent = task.parentID {
                parents[task.id] = parent
                pending[parent, default: 0] += 1
            }
            let own = direct(task)
            if own != Activity() { result[task.id] = own }
        }
        var leaves = tasks.compactMap { pending[$0.id] == nil ? $0.id : nil }
        while let id = leaves.popLast() {
            guard let parent = parents[id] else { continue }
            if let child = result[id] {
                var total = result[parent] ?? Activity()
                total.working = total.working || child.working
                if total.approval == nil { total.approval = child.approval }
                total.waiting = total.waiting || child.waiting
                total.finished = total.finished || child.finished
                total.news += child.news
                result[parent] = total
            }
            pending[parent, default: 0] -= 1
            if pending[parent] == 0 { leaves.append(parent) }
        }
        return result
    }

    /// One sidebar row per root. A family can be running and waiting at the same time.
    public struct Family<Project> {
        public let project: Project
        public let task: ProjectTask
        public fileprivate(set) var members: [ProjectTask] = []
        public fileprivate(set) var running = false
        public fileprivate(set) var waiting = false
        public fileprivate(set) var approvalIDs: Set<UUID> = []
        public var hasApproval: Bool { !approvalIDs.isEmpty }
        /// A report can wait for the coordinator while the branch continues to run.
        public var runningOnly: Bool { running && !hasApproval }
    }

    public static func families<Project>(
        _ active: [(project: Project, task: ProjectTask)], approvals: Set<UUID> = [], lookup: (Project, UUID) -> ProjectTask?
    ) -> [Family<Project>] {
        var rows: [Family<Project>] = []
        var indices: [UUID: Int] = [:]
        // The sidebar and menu can list every active descendant of the same branch.
        // Reuse resolved ancestors only within this snapshot so reparenting stays visible.
        var resolved: [UUID: Int] = [:]
        for (project, task) in active {
            var path: [UUID] = []
            let root = resolved[task.id].map { rows[$0].task } ?? root(of: task) { id in
                if let index = resolved[id] { return rows[index].task }
                path.append(id)
                return lookup(project, id)
            }
            let index = indices[root.id] ?? rows.count
            if index == rows.count {
                indices[root.id] = index
                rows.append(Family(project: project, task: root))
            }
            // Missing parents and cycles do not establish a reusable root.
            if root.parentID == nil {
                resolved[task.id] = index
                for id in path { resolved[id] = index }
            }
            rows[index].members.append(task)
            if approvals.contains(task.id) { rows[index].approvalIDs.insert(task.id) }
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
