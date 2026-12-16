import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The app a project's folders open in from AI Studio: the one the user chose, or AI Studio Code, found by its name
/// — installed as “AIStudio Code”, built as “AIStudioCode” — wherever it is (the user, 2026-12-16).
@MainActor
enum ProjectEditorApp {
    /// The chosen app's path in the defaults; empty for AI Studio Code.
    static let key = "ProjectEditorApp"

    /// Editors looked for by their bundle id, after AI Studio Code: VS Code and its kin, Zed, Xcode, JetBrains'.
    static let known = [
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.zed.Zed",
        "com.apple.dt.Xcode", "com.google.android.studio", "com.jetbrains.intellij", "com.jetbrains.intellij.ce",
        "com.jetbrains.WebStorm", "com.jetbrains.goland", "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce",
        "com.jetbrains.rider", "com.jetbrains.fleet", "com.sublimetext.4", "com.panic.Nova", "com.barebones.bbedit",
    ]

    /// The app projects open in: the chosen one while it is there, else AI Studio Code.
    static var current: URL? { app(chosen: UserDefaults.standard.string(forKey: key) ?? "") }

    static func app(chosen path: String) -> URL? {
        if !path.isEmpty, FileManager.default.fileExists(atPath: path) { return URL(filePath: path) }
        return ours()
    }

    /// AI Studio Code: by its name beside this app (a build's products), in the Applications folders and among the
    /// apps Launch Services knows; then by its bundle id.
    static func ours() -> URL? {
        let folders = [Bundle.main.bundleURL.deletingLastPathComponent(), URL(filePath: "/Applications")]
            + FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask)
        for folder in folders {
            let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            if let found = apps.first(where: isOurs) { return found }
        }
        if let found = NSWorkspace.shared.urlsForApplications(toOpen: URL.homeDirectory).first(where: isOurs) { return found }
        // A build of this app's kind — `.check` beside `.check` — then the released one.
        let suffix = (Bundle.main.bundleIdentifier ?? "").replacingOccurrences(of: "tech.ai-da.studio", with: "")
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "tech.ai-da.studio.code" + suffix)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "tech.ai-da.studio.code")
    }

    /// “AI Studio Code”, “AIStudio Code”, “AIStudioCode” and the like.
    static func isOurs(_ app: URL) -> Bool {
        app.pathExtension == "app" && looksLikeOurs(app.deletingPathExtension().lastPathComponent)
    }

    static func looksLikeOurs(_ name: String) -> Bool {
        name.lowercased().filter(\.isLetter) == "aistudiocode"
    }

    /// The editors on this Mac to choose from, AI Studio Code first, the chosen one among them.
    static func editors() -> [URL] {
        var apps: [URL] = []
        if let ours = ours() { apps.append(ours) }
        apps += known.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        if let current, !apps.contains(current) { apps.append(current) }
        var seen = Set<String>()
        return apps.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func name(of app: URL) -> String {
        let shown = FileManager.default.displayName(atPath: app.path)
        return shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
    }

    static func icon(of app: URL) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: app.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    /// Opens the folders in `app`; a failure is shown.
    static func open(_ folders: [URL], with app: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        Task {
            do {
                _ = try await NSWorkspace.shared.open(folders, withApplicationAt: app, configuration: configuration)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Any app, picked in Applications.
    static func chooseOther() -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose the app projects open in.")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// “Open in AI Studio Code” and “Open With”, whose choice is remembered for next time.
struct OpenInEditorItems: View {
    let folders: [URL]
    @AppStorage(ProjectEditorApp.key) private var chosen = ""

    var body: some View {
        let current = ProjectEditorApp.app(chosen: chosen)
        if let current {
            Button(String(localized: "Open in \(ProjectEditorApp.name(of: current))")) { ProjectEditorApp.open(folders, with: current) }
        }
        Menu("Open With") {
            ForEach(ProjectEditorApp.editors(), id: \.self) { app in
                Button {
                    choose(app)
                } label: {
                    Label { Text(verbatim: ProjectEditorApp.name(of: app) + (app == current ? " ✓" : "")) } icon: { Image(nsImage: ProjectEditorApp.icon(of: app)) }
                }
            }
            Divider()
            Button("Other…") {
                if let app = ProjectEditorApp.chooseOther() { choose(app) }
            }
        }
    }

    private func choose(_ app: URL) {
        // AI Studio Code isn't kept by its path: found again wherever it moves.
        chosen = ProjectEditorApp.isOurs(app) ? "" : app.path
        ProjectEditorApp.open(folders, with: app)
    }
}

/// The card's button: opens the project in its editor; the menu chooses another.
struct OpenInEditorButton: View {
    let folders: [URL]
    @AppStorage(ProjectEditorApp.key) private var chosen = ""

    var body: some View {
        let current = ProjectEditorApp.app(chosen: chosen)
        Menu {
            OpenInEditorItems(folders: folders)
        } label: {
            if let current { Image(nsImage: ProjectEditorApp.icon(of: current)) } else { Image(systemName: "chevron.left.forwardslash.chevron.right") }
        } primaryAction: {
            if let current { ProjectEditorApp.open(folders, with: current) } else if let app = ProjectEditorApp.chooseOther() {
                chosen = ProjectEditorApp.isOurs(app) ? "" : app.path
                ProjectEditorApp.open(folders, with: app)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(current.map { String(localized: "Open in \(ProjectEditorApp.name(of: $0))") } ?? String(localized: "Open in Editor"))
        .accessibilityLabel(current.map { String(localized: "Open in \(ProjectEditorApp.name(of: $0))") } ?? String(localized: "Open in Editor"))
    }
}
