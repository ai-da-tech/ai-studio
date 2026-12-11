import SwiftUI

/// How a project's page is laid out, chosen in Settings → Editor and in the View menu.
enum ProjectLayout: String, CaseIterable, Identifiable {
    /// Tasks and open files as tabs, the files panel on the right; one bar on top.
    case unified
    /// A switch between Tasks (the board and the chat, the whole width) and Code (files on the left, the editor,
    /// the task's chat on the right).
    case modes
    /// An IDE: files on the left, the editor in the middle, the task's chat always on the right.
    case ide

    static let key = "ProjectLayout"
    /// The layouts offered: One Bar is shown as Tasks | Code, the tasks no longer a tab among the files.
    static let offered: [ProjectLayout] = [.modes, .ide]
    /// The layout a stored one stands for: One Bar is Tasks | Code now.
    var shown: ProjectLayout { self == .unified ? .modes : self }
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .unified: "One Bar"
        case .modes: "Tasks | Code"
        case .ide: "IDE"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .unified: "Tasks and files as tabs, the files panel on the right."
        case .modes: "Switch between the task board and the code, with the task’s chat beside the code."
        case .ide: "Files on the left, the editor in the middle, the task’s chat on the right."
        }
    }
}

/// View → Project Layout.
struct ProjectLayoutCommands: Commands {
    @AppStorage(ProjectLayout.key) private var layout = ProjectLayout.unified

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Picker("Project Layout", selection: Binding(get: { layout.shown }, set: { layout = $0 })) {
                ForEach(ProjectLayout.offered) { Text($0.title).tag($0) }
            }
        }
    }
}
