import AppKit
import Store
import StudioArt
import SwiftUI

/// A window of the editor: one folder — its code, Git, terminal, runs and debugger — as VS Code opens one. No folder
/// yet: the welcome, with the folders opened lately. The folder's settings live in the editor's own database
/// (`AI Studio Code/editor.sqlite`), out of sight: no projects to make or edit, and nothing of AI Studio's.
struct EditorWindow: View {
    @Binding var folder: URL?
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let opened: OpenedFolders
    @Environment(\.openWindow) private var openWindow
    @State private var project: Project?
    @State private var windowID = UUID()
    @State private var noTask: ProjectTask.ID?
    @State private var cloning = false
    private var recent: RecentFolders { RecentFolders.shared }

    var body: some View {
        Group {
            if let project {
                let workspace = workspaces.workspace(for: project)
                ProjectView(project: project, projects: projects, workspace: workspace, taskID: $noTask,
                            edit: { NSWorkspace.shared.activateFileViewerSelecting([folder].compactMap(\.self)) }, newTask: {})
                    .onAppear { workspace.attachEditor(windowID) }
                    .onDisappear { workspace.detachEditor(windowID) }
                    .id(project.id)
            } else if let file = folder, !Self.isFolder(file) {
                SingleFileEditor(url: file) { folder = file.deletingLastPathComponent() }
                    .id(file)
            } else {
                EditorStart(open: { folder = $0 }, chooseAnything: chooseAnything, chooseFolder: chooseFolder, newFile: newFile, clone: { cloning = true })
            }
        }
        .sheet(isPresented: $cloning) {
            CloneSheet { folder = $0 }
        }
        .navigationTitle(folder?.lastPathComponent ?? "AIStudio Code")
        .toolbar(removing: .title)
        .frame(minWidth: 760, minHeight: 480)
        .focusedSceneValue(\.fileActions, FileActions(addProject: chooseFolder, openProject: chooseFolder, openAnything: chooseAnything,
                                                       newFile: newFile, clone: { cloning = true }))
        .task(id: folder) { show(folder) }
        .task {
            #if DEBUG
            // `-StudioDemo YES` opens the demo folder (`-StudioDemoFolder`, else this repository), for screenshots.
            if folder == nil, UserDefaults.standard.bool(forKey: "StudioDemo") {
                folder = URL(filePath: ((UserDefaults.standard.string(forKey: "StudioDemoFolder") ?? "~/Sources/ai-da/ai-studio") as NSString).expandingTildeInPath)
            }
            #endif
            openGivenFolders()
        }
        .onChange(of: opened.folders) { openGivenFolders() }
    }

    /// The folder's settings — found again by its path — and the folder among the recent ones.
    private func show(_ folder: URL?) {
        guard let folder else {
            project = nil
            return
        }
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            recent.forget(folder)
            self.folder = nil
            return
        }
        // A file alone opens without a project: its folder may be any folder, Downloads or the home.
        project = Self.isFolder(folder) ? projects.addLocal(folder: folder) : nil
        recent.note(folder)
    }

    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    /// Opens a folder here, as VS Code's Open Folder does in its window.
    private func chooseFolder() {
        if let chosen = projects.chooseFolder(prompt: String(localized: "Open")) { folder = chosen }
    }

    /// Open…: a file or a folder, as VS Code's Open on the Mac.
    private func chooseAnything() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Open")
        guard panel.runModal() == .OK, let first = panel.urls.first else { return }
        folder = first
        for other in panel.urls.dropFirst() { openWindow(value: other) }
    }

    /// New File…: where to keep it, then it opens to be written.
    private func newFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = String(localized: "Untitled.txt")
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { try Data().write(to: url) }
            if project == nil { folder = url } else { openWindow(value: url) }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Folders and files given from outside — the Dock, Finder's Open With, `open -a` — the first here when this window has none,
    /// the rest each in a window of its own.
    private func openGivenFolders() {
        guard !opened.folders.isEmpty else { return }
        var folders = opened.folders
        opened.folders = []
        if folder == nil { folder = folders.removeFirst() }
        for other in folders { openWindow(value: other) }
    }
}

/// The folders opened lately, newest first, for the welcome and File → Open Recent; the Dock's menu gets them too.
@MainActor @Observable
final class RecentFolders {
    static let shared = RecentFolders()
    private static let key = "EditorRecentFolders"

    private(set) var folders: [URL]

    private init() {
        // One entry a path: a folder written with its slash and without counted twice, and the list filled up with it.
        var seen = Set<String>()
        folders = (UserDefaults.standard.stringArray(forKey: Self.key) ?? []).map { URL(filePath: $0) }
            .filter { seen.insert(Self.path($0)).inserted }
    }

    /// A folder's or file's path without a trailing slash, to tell entries apart.
    private static func path(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func note(_ folder: URL) {
        folders.removeAll { Self.path($0) == Self.path(folder) }
        folders.insert(folder, at: 0)
        folders = Array(folders.prefix(20))
        save()
        NSDocumentController.shared.noteNewRecentDocumentURL(folder)
    }

    func forget(_ folder: URL) {
        folders.removeAll { Self.path($0) == Self.path(folder) }
        save()
    }

    func clear() {
        folders = []
        save()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    private func save() {
        UserDefaults.standard.set(folders.map(Self.path), forKey: Self.key)
    }
}
