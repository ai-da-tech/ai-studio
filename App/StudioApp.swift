import Store
import StudioArt
import SwiftUI

@main
struct StudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("AI Studio", id: "main") {
            MainWindow(projects: appDelegate.projects, chats: appDelegate.chats)
        }
        .defaultSize(width: 1240, height: 780)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            StatusMenu()
        } label: {
            Image(nsImage: StudioGlyph.menuBar)
                .accessibilityLabel("AI Studio")
        }
    }
}

/// The menu bar menu: what AI Studio is doing, then the ways in.
private struct StatusMenu: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // Stage 5 (docs/ROADMAP.md) fills this with running agents and the approval queue.
        Text("No agents running")
        Divider()
        Button("Open AI Studio") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit AI Studio") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let projects: ProjectList
    let chats = ProjectChats()

    override init() {
        do {
            projects = ProjectList(database: try StudioDatabase(url: StudioDatabase.defaultURL))
        } catch {
            projects = ProjectList(database: nil, openError: String(localized: "Can't open AI Studio's database: \(error.localizedDescription)"))
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppIconChoice.current() != .standard {
            AppIconChoice.apply(AppIconChoice.current())
        }
        #if DEBUG
        // `-StudioAddProject <folder>` adds a project at launch, so the sidebar and project page can be checked
        // without the folder panel.
        if let folder = UserDefaults.standard.string(forKey: "StudioAddProject") {
            projects.addLocal(folder: URL(filePath: (folder as NSString).expandingTildeInPath))
        }
        #endif
    }
}
