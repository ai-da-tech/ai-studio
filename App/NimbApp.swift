import SwiftUI

@main
struct NimbApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Nimb", id: "main") {
            MainWindow()
        }
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            StatusMenu(askPanel: appDelegate.askPanel)
        } label: {
            Image(nsImage: NimbGlyph.menuBar)
                .accessibilityLabel("Nimb")
        }
    }
}

private struct StatusMenu: View {
    let askPanel: AskPanelController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Ask Nimb… (⌃⌥Space)") { askPanel.show() }
        Button("Open Nimb") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Divider()
        Button("Quit Nimb") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let askPanel = AskPanelController()
    private var hotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hotKey = GlobalHotKey { [askPanel] in askPanel.toggle() }
    }
}
