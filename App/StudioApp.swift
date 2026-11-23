import StudioArt
import SwiftUI

@main
struct StudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("AI Studio", id: "main") {
            MainWindow(askPanel: appDelegate.askPanel)
        }
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            StatusMenu(askPanel: appDelegate.askPanel)
        } label: {
            Image(nsImage: StudioGlyph.menuBar)
                .accessibilityLabel("AI Studio")
        }
    }
}

/// The menu bar menu: what AI Studio is doing, then the ways in.
private struct StatusMenu: View {
    let askPanel: AskPanelController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // Stage 5 (docs/ROADMAP.md) fills this with running agents and the approval queue.
        Text("No agents running")
        Divider()
        Button("Ask…") { askPanel.show() }
            .keyboardShortcut(.space, modifiers: [.control, .option])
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
    let askPanel = AskPanelController()
    private var hotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppIconChoice.current() != .standard {
            AppIconChoice.apply(AppIconChoice.current())
        }
        hotKey = GlobalHotKey { [askPanel] in askPanel.toggle() }
        #if DEBUG
        // `-StudioShowAskPanel YES` opens the panel at launch over the main window, so a screenshot
        // shows its glass against AI Studio's own sky rather than whatever else is on screen.
        if UserDefaults.standard.bool(forKey: "StudioShowAskPanel") {
            Task { @MainActor [askPanel] in
                try? await Task.sleep(for: .seconds(1))
                askPanel.show(over: NSApp.windows.first { !($0 is NSPanel) && $0.isVisible })
            }
        }
        #endif
    }
}
