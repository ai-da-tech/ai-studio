import Environments
import Secrets
import Store
import SwiftUI

/// AI Studio Code: AI Studio's editor alone — the project's files, the code editor with its languages, Git, the
/// terminal, runs and the debugger — built from the same sources without agents, databases or clusters.
@main
struct EditorApp: App {
    @NSApplicationDelegateAdaptor(EditorDelegate.self) private var delegate

    var body: some Scene {
        // A window for each folder, as VS Code has them; restored as they were left.
        WindowGroup(Text(verbatim: "AIStudio Code"), id: "main", for: URL.self) { $folder in
            EditorWindow(folder: $folder, projects: delegate.projects, workspaces: delegate.workspaces, opened: delegate.opened)
        }
        .defaultSize(width: 1240, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                AboutButton()
                Divider()
                CheckForUpdatesButton()
            }
            FileCommands()
            NavigateCommands()
            CodeGitCommands()
            TreeCommands()
        }

        Window("Application Inspector", id: "app-inspector") {
            AppInspectionView()
        }
        .defaultSize(width: 940, height: 620)

        Window("About", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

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
        // The folders' settings — breakpoints, run configurations, the layout — in the editor's own database, found
        // again by the folder's path; AI Studio's projects stay AI Studio's. Secrets stay in memory: the editor has
        // no MCP servers or task sources to read them for.
        do {
            #if DEBUG
            let database = UserDefaults.standard.bool(forKey: "StudioDemo") ? try StudioDatabase() : try StudioDatabase(url: Self.databaseURL)
            #else
            let database = try StudioDatabase(url: Self.databaseURL)
            #endif
            projects = ProjectList(database: database)
        } catch {
            projects = ProjectList(database: nil, openError: String(localized: "Can't open the editor's database: \(error.localizedDescription)"))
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
        // Folders open as folders, files alone, each where VS Code would put it.
        opened.folders.append(contentsOf: urls.filter(\.isFileURL))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private var waitingForShutdown = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if waitingForShutdown { return .terminateLater }
        let stopping = workspaces.workspaces.values.flatMap { $0.stopProjectProcesses() }
        guard !stopping.isEmpty else { return .terminateNow }
        waitingForShutdown = true
        Task {
            for task in stopping { await task.value }
            guard waitingForShutdown else { return }
            waitingForShutdown = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task {
            try? await Task.sleep(for: .seconds(25))
            guard waitingForShutdown else { return }
            waitingForShutdown = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The sandboxes the editor kept running stop by themselves, as sbx stops one without a session.
        SandboxKeepAlive.shared.releaseAll()
    }

    /// `AI Studio Code/editor.sqlite` in Application Support.
    private static var databaseURL: URL {
        let folder = URL.applicationSupportDirectory.appending(path: "AI Studio Code")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "editor.sqlite")
    }
}

/// Folders given from outside, waiting for a window to open them.
@MainActor @Observable
final class OpenedFolders {
    var folders: [URL] = []
}
