import Secrets
import Store
import SwiftUI

/// AI Studio Code: AI Studio's editor alone — the project's files, the code editor with its languages, Git, the
/// terminal, runs and the debugger — built from the same sources without agents, databases or clusters.
@main
struct EditorApp: App {
    @NSApplicationDelegateAdaptor(EditorDelegate.self) private var delegate

    var body: some Scene {
        Window("AI Studio Code", id: "main") {
            EditorWindow(projects: delegate.projects, workspaces: delegate.workspaces, opened: delegate.opened)
        }
        .defaultSize(width: 1240, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton()
            }
            FileCommands()
            TreeCommands()
        }

        Window("Software Update", id: "updates") {
            SoftwareUpdateView(update: .shared)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
        }
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class EditorDelegate: NSObject, NSApplicationDelegate {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    /// Folders given to the editor from outside — dropped on its Dock icon, Open With in Finder, `open -a`.
    let opened = OpenedFolders()

    override init() {
        // The projects are AI Studio's own list, so a project opened in one is there in the other. Secrets stay in
        // memory: the editor has no MCP servers or task sources to read them for, and AI Studio's Keychain items
        // would ask another app for access.
        do {
            #if DEBUG
            let database = UserDefaults.standard.bool(forKey: "StudioDemo") ? try Self.demoDatabase() : try StudioDatabase(url: StudioDatabase.defaultURL)
            #else
            let database = try StudioDatabase(url: StudioDatabase.defaultURL)
            #endif
            projects = ProjectList(database: database)
        } catch {
            projects = ProjectList(database: nil, openError: String(localized: "Can't open AI Studio's database: \(error.localizedDescription)"))
        }
        workspaces = TaskWorkspaces(store: nil, vault: MemoryVault())
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Writing to a program that has quit — a language server, a debug adapter — fails with EPIPE instead of
        // ending the editor.
        signal(SIGPIPE, SIG_IGN)
        AppTheme.apply()
        SoftwareUpdate.shared.checkInBackground()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        opened.folders.append(contentsOf: folders)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    #if DEBUG
    /// `-StudioDemo YES`: a database in memory with this repository as its project, for screenshots.
    private static func demoDatabase() throws -> StudioDatabase {
        let database = try StudioDatabase()
        let folder = UserDefaults.standard.string(forKey: "StudioDemoFolder") ?? "~/Sources/ai-da/ai-studio"
        _ = try database.projects.addLocal(folder: URL(filePath: (folder as NSString).expandingTildeInPath))
        return database
    }
    #endif
}

/// Folders waiting for the window to open them as projects.
@MainActor @Observable
final class OpenedFolders {
    var folders: [URL] = []
}
