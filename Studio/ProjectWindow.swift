import Store
import SwiftUI

/// Which project a window of its own shows, and whether its Code or its Tasks.
struct ProjectWindowTarget: Codable, Hashable {
    var project: Project.ID
    var code: Bool
}

/// A project's Tasks or Code in a window of its own, to put on another desktop — the tasks on one, the code on another
/// (the user, 2026-12-14). It is the same project as in the main window: its tasks, agents, runs and open files are
/// shared, so a file edited here is edited there.
struct ProjectWindow: View {
    let target: ProjectWindowTarget?
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @Environment(\.openWindow) private var openWindow
    @State private var taskID: ProjectTask.ID?
    @State private var editedProject: Project?
    @State private var newTaskProject: Project?

    var body: some View {
        Group {
            if let target, let project = projects.project(target.project) {
                ProjectView(
                    project: project,
                    projects: projects,
                    workspace: workspaces.workspace(for: project),
                    taskID: $taskID,
                    edit: { editedProject = project },
                    newTask: { newTaskProject = project },
                    startMode: target.code ? .editor : .agents,
                    openInWindow: { mode in openWindow(id: "project", value: ProjectWindowTarget(project: project.id, code: mode == .editor)) }
                )
                // Named in the Window menu and Mission Control; the bar shows the project, the bottom Tasks or Code.
                .navigationTitle(target.code ? Text("\(project.name) — Code") : Text("\(project.name) — Tasks"))
                .toolbar(removing: .title)
                .sheet(item: $editedProject) { project in
                    ProjectSettingsSheet(project: project, projects: projects) { editedProject = nil }
                }
                .sheet(item: $newTaskProject) { project in
                    NewTaskSheet(projectName: project.name) { title, details, files in
                        if let title {
                            guard let task = workspaces.workspace(for: project).create(title: title, details: details, files: files) else { return }
                            taskID = task.id
                        }
                        newTaskProject = nil
                    }
                }
            } else {
                ContentUnavailableView("The project is gone", systemImage: "folder.badge.questionmark",
                                       description: Text("It was removed from AI Studio. Close this window."))
            }
        }
        .frame(minWidth: 760, minHeight: 480)
    }
}
