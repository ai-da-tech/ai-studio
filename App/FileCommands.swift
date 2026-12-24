import CodeEditing
import SwiftUI

/// What the File menu asks of the main window.
struct FileActions {
    /// The New Project window: folders on this Mac or git repositories, and where they run.
    let addProject: () -> Void
    /// A folder on this Mac, added as a project at once.
    let openProject: () -> Void
    /// AI Studio's chats; the editor has none.
    var newChat: (() -> Void)?
    /// The editor's Open…, New File… and Clone Git Repository…: a file or a folder, as VS Code has them.
    var openAnything: (() -> Void)?
    var newFile: (() -> Void)?
    var clone: (() -> Void)?
}

/// What the File menu asks of the project shown, such as Go to File.
struct ProjectMenuAction {
    let run: () -> Void
}

extension FocusedValues {
    @Entry var fileActions: FileActions?
    @Entry var saveAllFiles: ProjectMenuAction?
    /// Go to File in the project shown: across all its repositories.
    @Entry var goToFile: ProjectMenuAction?
    /// Go to Resource on the Kubernetes page: ⇧⌘O there, where Go to File has nothing to find.
    @Entry var goToResource: ProjectMenuAction?
    /// Find in Files in the project shown.
    @Entry var findInFiles: ProjectMenuAction?
    /// The project's Tasks, or its Code, in a window of its own — for another desktop.
    @Entry var openTasksWindow: ProjectMenuAction?
    @Entry var openCodeWindow: ProjectMenuAction?
    /// Search Chats and Tasks in AI Studio's main window.
    @Entry var searchHistory: ProjectMenuAction?
}

/// File → New Chat, Add Project…, Open Project…: projects come in from here, not from the sidebar.
struct FileCommands: Commands {
    @AppStorage(EditorKeymap.storageKey) private var keymap = EditorKeymap()
    @FocusedValue(\.saveAllFiles) private var saveAllFiles
    @FocusedValue(\.fileActions) private var actions
    @FocusedValue(\.goToFile) private var goToFile
    @FocusedValue(\.findInFiles) private var findInFiles
    @FocusedValue(\.goToResource) private var goToResource
    @FocusedValue(\.openTasksWindow) private var openTasksWindow
    @FocusedValue(\.openCodeWindow) private var openCodeWindow
    @FocusedValue(\.searchHistory) private var searchHistory
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            Button("Save All") { saveAllFiles?.run() }
                .keyboardShortcut(keymap.shortcut(.saveAll))
                .disabled(saveAllFiles == nil)
        }
        CommandGroup(replacing: .newItem) {
            #if !EDITOR_ONLY
            Button("New Chat") { actions?.newChat?() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(actions?.newChat == nil)
            Divider()
            #endif
            #if EDITOR_ONLY
            // Folders, as VS Code opens them: no projects in the editor.
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New File…") {
                if let newFile = actions?.newFile { newFile() } else { openWindow(id: "main") }
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Open…") {
                if let open = actions?.openAnything { open() } else { openWindow(id: "main") }
            }
            .keyboardShortcut("o", modifiers: .command)
            Button("Open Folder…") {
                if let actions { actions.openProject() } else { openWindow(id: "main") }
            }
            Button("Clone Git Repository…") { actions?.clone?() }
                .disabled(actions?.clone == nil)
            Menu("Open Recent") {
                ForEach(RecentFolders.shared.folders, id: \.self) { folder in
                    Button(folder.lastPathComponent) { openWindow(value: folder) }
                }
                Divider()
                Button("Clear Menu") { RecentFolders.shared.clear() }
                    .disabled(RecentFolders.shared.folders.isEmpty)
            }
            #else
            Button("Add Project…") { actions?.addProject() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(actions == nil)
            Button("Open Project…") { actions?.openProject() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions == nil)
            #endif
            Divider()
            if let goToResource {
                Button("Go to Resource…") { goToResource.run() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            } else {
                Button("Go to File…") { goToFile?.run() }
                    .keyboardShortcut(keymap.shortcut(.goToFile))
                    .disabled(goToFile == nil)
            }
            #if EDITOR_ONLY
            Button("Find in Files…") { findInFiles?.run() }
                .keyboardShortcut(keymap.shortcut(.findInFiles))
                .disabled(findInFiles == nil)
            #else
            // ⇧⌘F finds in a project's files where there are files to search, as Go to Resource takes ⇧⌘O on the
            // Kubernetes page; elsewhere in the main window it searches chats and tasks, which ⌥⇧⌘F always does.
            let searchTakesKey = findInFiles == nil && searchHistory != nil
            Button("Find in Files…") { findInFiles?.run() }
                .keyboardShortcut(searchTakesKey ? nil : keymap.shortcut(.findInFiles))
                .disabled(findInFiles == nil)
            Button("Search Chats and Tasks…") { searchHistory?.run() }
                .keyboardShortcut("f", modifiers: searchTakesKey ? [.command, .shift] : [.command, .shift, .option])
                .disabled(searchHistory == nil)
            #endif
        }
        #if !EDITOR_ONLY
        // A project's tasks on one desktop and its code on another (the user, 2026-12-14).
        CommandGroup(before: .windowList) {
            Button("Open Tasks in New Window") { openTasksWindow?.run() }
                .disabled(openTasksWindow == nil)
            Button("Open Code in New Window") { openCodeWindow?.run() }
                .disabled(openCodeWindow == nil)
            Divider()
        }
        #endif
    }
}
