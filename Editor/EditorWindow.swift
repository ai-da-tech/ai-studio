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
    @State private var noTask: ProjectTask.ID?
    private var recent: RecentFolders { RecentFolders.shared }

    var body: some View {
        Group {
            if let project {
                ProjectView(project: project, projects: projects, workspace: workspaces.workspace(for: project), taskID: $noTask,
                            edit: { NSWorkspace.shared.activateFileViewerSelecting([folder].compactMap(\.self)) }, newTask: {})
                    .id(project.id)
            } else {
                welcome
            }
        }
        .navigationTitle(folder?.lastPathComponent ?? "AIStudio Code")
        .toolbar(removing: .title)
        .frame(minWidth: 760, minHeight: 480)
        .focusedSceneValue(\.fileActions, FileActions(addProject: chooseFolder, openProject: chooseFolder))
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

    private var welcome: some View {
        VStack(spacing: 22) {
            VStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 40)).foregroundStyle(.secondary)
                Text(verbatim: "AIStudio Code").font(.title.weight(.semibold))
                Text("Open a folder to edit, run and debug its code, with Git and a terminal.").foregroundStyle(.secondary)
            }
            Button("Open Folder…", action: chooseFolder)
                .controlSize(.large)
                .keyboardShortcut("o", modifiers: .command)
            if !recent.folders.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recent").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 4)
                    ForEach(recent.folders.prefix(10), id: \.self) { url in
                        Button {
                            folder = url
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder").foregroundStyle(StudioColor.accent)
                                Text(verbatim: url.lastPathComponent)
                                Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 3)
                        .contextMenu {
                            Button("Open in New Window") { openWindow(value: url) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            Divider()
                            Button("Remove from Recent") { recent.forget(url) }
                        }
                    }
                }
                .frame(width: 420)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        project = projects.addLocal(folder: folder)
        recent.note(folder)
    }

    /// Opens a folder here, as VS Code's Open Folder does in its window.
    private func chooseFolder() {
        if let chosen = projects.chooseFolder(prompt: String(localized: "Open")) { folder = chosen }
    }

    /// Folders given from outside — the Dock, Finder's Open With, `open -a` — the first here when this window has none,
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
        folders = (UserDefaults.standard.stringArray(forKey: Self.key) ?? []).map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    func note(_ folder: URL) {
        folders.removeAll { $0.standardizedFileURL == folder.standardizedFileURL }
        folders.insert(folder, at: 0)
        folders = Array(folders.prefix(20))
        save()
        NSDocumentController.shared.noteNewRecentDocumentURL(folder)
    }

    func forget(_ folder: URL) {
        folders.removeAll { $0.standardizedFileURL == folder.standardizedFileURL }
        save()
    }

    func clear() {
        folders = []
        save()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    private func save() {
        UserDefaults.standard.set(folders.map { $0.path(percentEncoded: false) }, forKey: Self.key)
    }
}
