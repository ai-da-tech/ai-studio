import Store
import StudioArt
import SwiftUI

/// The editor's window: the projects on the left, the picked one's code, Git, terminal and debugger on the right —
/// the same project page AI Studio shows, without its tasks, chats, databases and clusters.
struct EditorWindow: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let opened: OpenedFolders
    @AppStorage("EditorProject") private var picked: String = ""
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var showsNewProject = false
    @State private var editedProject: Project?
    @State private var noTask: ProjectTask.ID?

    private var selection: Binding<Project.ID?> {
        Binding(get: { UUID(uuidString: picked) }, set: { picked = $0?.uuidString ?? "" })
    }

    private var project: Project? { selection.wrappedValue.flatMap(projects.project) }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: selection) {
                Section("Projects") {
                    ForEach(projects.projects) { project in
                        Label { Text(verbatim: project.name) } icon: { Image(systemName: "folder") }
                            .tag(project.id)
                            .contextMenu {
                                Button("Edit Project…") { editedProject = project }
                                Button("Show in Finder") { projects.revealInFinder(project) }
                                    .disabled(project.localFolders.isEmpty)
                                Divider()
                                Button("Remove from the List") {
                                    if selection.wrappedValue == project.id { selection.wrappedValue = nil }
                                    projects.remove(project)
                                }
                            }
                    }
                }
            }
            .overlay {
                if projects.projects.isEmpty {
                    VStack(spacing: 8) {
                        Text("No projects yet").foregroundStyle(.secondary)
                        Button("Open a Folder…", action: openFolder)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = projects.errorMessage {
                    Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).padding(8)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 400)
        } detail: {
            if let project {
                ProjectView(project: project, projects: projects, workspace: workspaces.workspace(for: project), taskID: $noTask,
                            edit: { editedProject = project }, newTask: {})
                    .id(project.id)
            } else {
                ContentUnavailableView {
                    Label("AI Studio Code", systemImage: "chevron.left.forwardslash.chevron.right")
                } description: {
                    Text("Open a folder to edit, run and debug its code, with Git and a terminal.")
                } actions: {
                    Button("Open a Folder…", action: openFolder)
                    Button("Add a Project…") { showsNewProject = true }
                }
            }
        }
        .navigationTitle(project?.name ?? "AI Studio Code")
        .toolbar(removing: .title)
        .frame(minWidth: 760, minHeight: 480)
        .focusedSceneValue(\.fileActions, FileActions(addProject: { showsNewProject = true }, openProject: openFolder))
        .sheet(isPresented: $showsNewProject) {
            NewProjectSheet(projects: projects) { project in
                showsNewProject = false
                if let project { selection.wrappedValue = project.id }
            }
        }
        .sheet(item: $editedProject) { project in
            ProjectSettingsSheet(project: project, projects: projects) { editedProject = nil }
        }
        .task {
            // The project shown last, else the first one.
            for _ in 0..<20 where projects.projects.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            #if DEBUG
            // `-StudioSelectProject <name>` opens that project, for screenshots.
            if let name = UserDefaults.standard.string(forKey: "StudioSelectProject"), let found = projects.projects.first(where: { $0.name == name }) {
                selection.wrappedValue = found.id
            }
            #endif
            if project == nil { selection.wrappedValue = projects.projects.first?.id }
            openGivenFolders()
        }
        .onChange(of: opened.folders) { openGivenFolders() }
    }

    /// Opens the folders given from outside, each as its project — the one that has it already, or a new one —
    /// and shows the last.
    private func openGivenFolders() {
        guard !opened.folders.isEmpty else { return }
        let folders = opened.folders
        opened.folders = []
        for folder in folders {
            if let project = projects.addLocal(folder: folder) { selection.wrappedValue = project.id }
        }
    }

    private func openFolder() {
        if let folder = projects.chooseFolder(prompt: String(localized: "Open")), let project = projects.addLocal(folder: folder) {
            selection.wrappedValue = project.id
        }
    }
}
