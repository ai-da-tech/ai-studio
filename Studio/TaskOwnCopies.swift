import Environments
import Foundation
import Store

// Tasks side by side: in a project set to it (Edit Project → Where It Runs), each task works in its own git
// worktree on its own branch, made where the project is before its first turn. The agent's file and shell tools,
// Claude Code and Codex, checkpoints, the task's diff and Commit & Pull Request all use it; the main working copy
// and the other tasks are left alone. A done or deleted task's worktree goes, unless something in it is left
// uncommitted.

extension TaskWorkspace {
    /// The task's folders: each of the project's repositories, or its own worktree of it.
    func folders(for taskID: ProjectTask.ID) -> [String] {
        let folders = ProjectHosts.folders(of: project)
        guard let own = ownCopy(of: taskID) else { return folders }
        return folders.map { own.folders[$0] ?? $0 }
    }

    /// The task's own worktrees and their branch, if it has them.
    func ownCopy(of taskID: ProjectTask.ID) -> (branch: String, folders: [String: String])? {
        (entries[taskID] ?? perform({ try $0.entries(of: taskID) }) ?? []).worktree
    }

    /// Whether the task is to get its own worktrees before its next turn.
    func needsOwnCopy(_ taskID: ProjectTask.ID) -> Bool {
        project.worktrees && ownCopy(of: taskID) == nil && !ProjectHosts.folders(of: project).isEmpty
    }

    /// The branch a task's worktrees go on: the project's rules, else AI Studio's `ai/<id>-<title>`.
    func ownBranch(for task: ProjectTask) -> String {
        rules.branch(key: task.source.label, title: task.title, id: task.id, type: "feat")
            ?? GitPublish.branchName(taskID: task.id, title: task.title)
    }

    /// Makes the task's worktrees, one per repository, and notes them in its history; nil when done, else why not.
    func makeOwnCopy(_ taskID: ProjectTask.ID) async -> String? {
        guard needsOwnCopy(taskID), let task = task(taskID) else { return nil }
        let host = ProjectHosts.host(for: project)
        let branch = ownBranch(for: task)
        var made: [String: String] = [:]
        for folder in ProjectHosts.folders(of: project) {
            do {
                made[folder] = try await TaskWorktrees.make(of: folder, task: taskID, branch: branch, on: host)
            } catch {
                // Half a set is no use: the ones made go again, so the next turn tries from the start.
                for (repository, worktree) in made { await TaskWorktrees.remove(worktree, of: repository, branch: branch, on: host) }
                return String(localized: "The task’s own working copy couldn’t be made in \((folder as NSString).lastPathComponent): \(error.localizedDescription)")
            }
        }
        let entry = TaskEntry(taskID: taskID, kind: .worktree(branch: branch, folders: made))
        guard perform({ try $0.append(entry) }) != nil else {
            for (repository, worktree) in made { await TaskWorktrees.remove(worktree, of: repository, branch: branch, on: host) }
            return String(localized: "Could not save the working copy. Task stopped.")
        }
        entries[taskID] = perform { try $0.entries(of: taskID) } ?? ((entries[taskID] ?? []) + [entry])
        return nil
    }

    /// Removes the task's worktrees that have nothing left uncommitted; the rest stay, noted as still its own.
    func releaseOwnCopy(_ taskID: ProjectTask.ID) async {
        guard let own = ownCopy(of: taskID) else { return }
        let host = ProjectHosts.host(for: project)
        var kept: [String: String] = [:]
        for (folder, worktree) in own.folders where await !TaskWorktrees.remove(worktree, of: folder, branch: own.branch, on: host) {
            kept[folder] = worktree
        }
        guard kept != own.folders else { return }
        perform { try $0.append(TaskEntry(taskID: taskID, kind: .worktree(branch: own.branch, folders: kept))) }
    }

    /// Where the task's accepted changes are committed: its own worktree, where everything is the task's and so
    /// all of it is taken, or the main repository, where what is accepted in Changes is.
    func publishPlace(for taskID: ProjectTask.ID, folder: String) -> (host: any ProjectHost, folder: String, ownCopy: Bool)? {
        guard folders(for: taskID).contains(folder) else { return nil }
        return (ProjectHosts.host(for: project), folder, ownCopy(of: taskID)?.folders.values.contains(folder) == true)
    }
}
