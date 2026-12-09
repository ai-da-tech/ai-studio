import SwiftUI

/// What the File menu asks of the main window.
struct FileActions {
    /// The New Project window: folders on this Mac or git repositories, and where they run.
    let addProject: () -> Void
    /// A folder on this Mac, added as a project at once.
    let openProject: () -> Void
    /// AI Studio's chats; the editor has none.
    var newChat: (() -> Void)?
}

/// What the File menu asks of the project shown, such as Go to File.
struct ProjectMenuAction {
    let run: () -> Void
}

extension FocusedValues {
    @Entry var fileActions: FileActions?
    /// Go to File in the project shown: across all its repositories.
    @Entry var goToFile: ProjectMenuAction?
    /// Go to Resource on the Kubernetes page: ⇧⌘O there, where Go to File has nothing to find.
    @Entry var goToResource: ProjectMenuAction?
    /// Find in Files in the project shown.
    @Entry var findInFiles: ProjectMenuAction?
}

/// File → New Chat, Add Project…, Open Project…: projects come in from here, not from the sidebar.
struct FileCommands: Commands {
    @FocusedValue(\.fileActions) private var actions
    @FocusedValue(\.goToFile) private var goToFile
    @FocusedValue(\.findInFiles) private var findInFiles
    @FocusedValue(\.goToResource) private var goToResource

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            #if !EDITOR_ONLY
            Button("New Chat") { actions?.newChat?() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(actions?.newChat == nil)
            Divider()
            #endif
            Button("Add Project…") { actions?.addProject() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(actions == nil)
            Button("Open Project…") { actions?.openProject() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions == nil)
            Divider()
            if let goToResource {
                Button("Go to Resource…") { goToResource.run() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            } else {
                Button("Go to File…") { goToFile?.run() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(goToFile == nil)
            }
            Button("Find in Files…") { findInFiles?.run() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(findInFiles == nil)
        }
    }
}
