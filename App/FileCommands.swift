import SwiftUI

/// What the File menu asks of the main window.
struct FileActions {
    /// The New Project window: folders on this Mac or git repositories, and where they run.
    let addProject: () -> Void
    /// A folder on this Mac, added as a project at once.
    let openProject: () -> Void
    let newChat: () -> Void
}

extension FocusedValues {
    @Entry var fileActions: FileActions?
}

/// File → New Chat, Add Project…, Open Project…: projects come in from here, not from the sidebar.
struct FileCommands: Commands {
    @FocusedValue(\.fileActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { actions?.newChat() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(actions == nil)
            Divider()
            Button("Add Project…") { actions?.addProject() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(actions == nil)
            Button("Open Project…") { actions?.openProject() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions == nil)
        }
    }
}
