import Foundation

/// Resolve session choices along a task's ancestry. Never grant through an invalid tree.
public enum TaskBranch {
    public static func inheritsAuto(_ task: ProjectTask, lookup: (UUID) -> ProjectTask?,
                                    choice: (UUID) -> Bool?) -> Bool {
        var seen: Set<UUID> = [task.id]
        var next = task.parentID
        var nearest: Bool?
        while let id = next {
            guard seen.insert(id).inserted, let parent = lookup(id), parent.projectID == task.projectID else { return false }
            if nearest == nil { nearest = choice(id) }
            next = parent.parentID
        }
        return nearest == true
    }
}
