import AppKit
import Environments
import Store
import SwiftUI

/// A file, and a line in it, to open in another editor.
struct EditorTarget {
    let path: String
    var line: Int?
    let environment: ProjectEnvironment
}

/// The editor beside AI Studio's own that files open in, chosen in Settings → Editor from those installed;
/// none by default. Editors with a link scheme open at the line; the others open the file.
enum ExternalEditor {
    struct App: Identifiable, Hashable, Sendable {
        /// The bundle identifier, or `gram` for ai-editor, found by the app that takes its links.
        let id: String
        let name: String
        let url: URL
    }

    static let key = "editor.externalEditor"
    static let system = "system-default"
    static let gram = "gram"

    /// Known editors: bundle identifier, name, and the scheme of their `<scheme>://file/<path>:<line>` links.
    private static let known: [(id: String, name: String, scheme: String?)] = [
        ("tech.ai-da.studio.code", "AI Studio Code", nil),
        ("com.apple.TextEdit", "TextEdit", nil),
        ("com.microsoft.VSCode", "Visual Studio Code", "vscode"),
        ("com.microsoft.VSCodeInsiders", "Visual Studio Code Insiders", "vscode-insiders"),
        ("com.todesktop.230313mzl4w4u92", "Cursor", "cursor"),
        ("com.exafunction.windsurf", "Windsurf", "windsurf"),
        ("dev.zed.Zed", "Zed", "zed"),
        ("com.apple.dt.Xcode", "Xcode", nil),
        ("com.jetbrains.intellij", "IntelliJ IDEA", nil),
        ("com.jetbrains.intellij.ce", "IntelliJ IDEA CE", nil),
        ("com.jetbrains.goland", "GoLand", nil),
        ("com.jetbrains.pycharm", "PyCharm", nil),
        ("com.jetbrains.pycharm.ce", "PyCharm CE", nil),
        ("com.jetbrains.WebStorm", "WebStorm", nil),
        ("com.jetbrains.CLion", "CLion", nil),
        ("com.jetbrains.rider", "Rider", nil),
        ("com.jetbrains.rustrover", "RustRover", nil),
        ("com.jetbrains.fleet", "Fleet", nil),
        ("com.google.android.studio", "Android Studio", nil),
        ("com.sublimetext.4", "Sublime Text", nil),
        ("com.panic.Nova", "Nova", nil),
        ("com.barebones.bbedit", "BBEdit", nil),
        ("com.macromates.TextMate", "TextMate", nil),
        ("com.coteditor.CotEditor", "CotEditor", nil),
    ]

    /// The editors on this Mac: ai-editor when an app takes `gram://` links, then the known ones installed.
    static var installed: [App] {
        var apps: [App] = []
        if let probe = URL(string: "\(EditorLink.scheme)://file/"), let url = NSWorkspace.shared.urlForApplication(toOpen: probe) {
            apps.append(App(id: gram, name: "ai-editor", url: url))
        }
        for editor in known {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.id) {
                apps.append(App(id: editor.id, name: editor.name, url: url))
            }
        }
        return apps
    }

    @MainActor static func app(_ id: String) -> App? {
        id.isEmpty ? nil : installed.first { $0.id == id }
    }

    /// Whether the editor can reach the file: ai-editor connects to SSH hosts itself; the others open files on
    /// this Mac. A sandbox's files are out of reach.
    static func reaches(_ app: App, _ target: EditorTarget) -> Bool {
        switch target.environment {
        case .local: true
        case .ssh: app.id == gram
        case .sandbox: false
        }
    }

    /// Opens the file; says why not.
    @MainActor static func open(_ target: EditorTarget, in app: App) async -> String? {
        let destination: URL
        if app.id == gram {
            guard let link = EditorLink.url(path: target.path, line: target.line, environment: target.environment) else {
                return String(localized: "ai-editor can’t reach this file.")
            }
            destination = link
        } else if let scheme = known.first(where: { $0.id == app.id })?.scheme,
           let link = URL(string: "\(scheme)://file\(target.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target.path)" + (target.line.map { ":\($0)" } ?? "")) {
            destination = link
        } else {
            destination = URL(filePath: target.path)
        }
        do {
            _ = try await NSWorkspace.shared.open([destination], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// The chosen editor's button, with its icon; nothing when none is chosen or it can't reach the file.
struct ExternalEditorButton: View {
    let target: EditorTarget?
    @Binding var problem: String?
    @AppStorage(ExternalEditor.key) private var chosen = ""

    var body: some View {
        if let target, let app = ExternalEditor.app(chosen), ExternalEditor.reaches(app, target) {
            Button {
                Task { problem = await ExternalEditor.open(target, in: app) }
            } label: {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path(percentEncoded: false)))
                    .resizable()
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.borderless)
            .help(Text("Open in \(app.name)"))
            .accessibilityLabel(Text("Open in \(app.name)"))
        }
    }
}
