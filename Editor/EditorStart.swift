import AppKit
import CodeEditing
import StudioArt
import SwiftUI

/// The editor's start, as VS Code's: what to begin with — a new file, a file or a folder, a repository to clone — and
/// what was open lately. An empty window with one button looked as if something had gone wrong (the user, 2026-12-13).
struct EditorStart: View {
    let open: (URL) -> Void
    let chooseAnything: () -> Void
    let chooseFolder: () -> Void
    let newFile: () -> Void
    let clone: () -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var trashTarget: URL?
    private var recent: RecentFolders { RecentFolders.shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "AIStudio Code").font(.largeTitle.weight(.semibold))
                        Text("Edit, run and debug code — with Git and a terminal.").font(.title3).foregroundStyle(.secondary)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 56) { startSections }
                    VStack(alignment: .leading, spacing: 24) { startSections }
                }
                VStack(alignment: .leading, spacing: 6) {
                    heading("Tips")
                    tip("Drop a folder or a file on the window or the Dock icon to open it.")
                    tip("In Terminal: open -a \"AIStudio Code\" <folder or file>")
                    tip("A folder gets its files, Git, the terminal, runs and the debugger; a file alone opens just to edit.")
                }
            }
            .padding(48)
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .modifier(EditorTrashDialog(target: $trashTarget) { _ in })
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first else { return false }
            open(first)
            for other in urls.dropFirst() { openWindow(value: other) }
            return true
        }
    }

    @ViewBuilder private var startSections: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Get Started")
            action("New File…", symbol: "doc.badge.plus", shortcut: "⌘N", run: newFile)
            action("Open…", symbol: "doc", shortcut: "⌘O", run: chooseAnything)
            action("Open Folder…", symbol: "folder", shortcut: nil, run: chooseFolder)
            action("Clone Git Repository…", symbol: "arrow.down.circle", shortcut: nil, run: clone)
        }
        .frame(maxWidth: 260, alignment: .leading)
        VStack(alignment: .leading, spacing: 10) {
            heading("Recent")
            if recent.folders.isEmpty {
                Text("Folders and files you open show here.").foregroundStyle(.secondary)
            }
            ForEach(recent.folders.prefix(12), id: \.self) { url in recentRow(url) }
        }
        .frame(maxWidth: 460, alignment: .leading)
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.headline).foregroundStyle(.secondary)
    }

    private func action(_ title: LocalizedStringKey, symbol: String, shortcut: String?, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(StudioColor.accent).frame(width: 20)
                Text(title).foregroundStyle(StudioColor.accent)
                Spacer(minLength: 8)
                if let shortcut { Text(verbatim: shortcut).font(.callout).foregroundStyle(.tertiary) }
            }
            .font(.body)
            .contentShape(Rectangle())
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.roundedRectangle(radius: 10))
    }

    private func recentRow(_ url: URL) -> some View {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? true
        return Button {
            open(url)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isFolder ? "folder" : "doc.text").foregroundStyle(StudioColor.accent).frame(width: 18)
                Text(verbatim: url.lastPathComponent).foregroundStyle(StudioColor.accent)
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: url.path(percentEncoded: false)))
        .contextMenu {
            Button("Open in New Window") { openWindow(value: url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashTarget = url }
            Divider()
            Button("Remove from Recent") { recent.forget(url) }
        }
    }

    private func tip(_ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "lightbulb") }
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

/// Clone Git Repository: its address and the folder to put it in; the clone opens when it's done.
struct CloneSheet: View {
    let done: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var parent: URL = {
        let sources = URL.homeDirectory.appending(path: "Sources")
        return FileManager.default.fileExists(atPath: sources.path(percentEncoded: false)) ? sources : .homeDirectory
    }()
    @State private var cloning = false
    @State private var problem: String?

    /// The folder's name: the repository's, without `.git`.
    private var name: String {
        let last = address.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone Git Repository").font(.title3.weight(.semibold))
            Form {
                TextField("Repository", text: $address, prompt: Text(verbatim: "https://github.com/owner/name.git"))
                LabeledContent("Into") {
                    HStack {
                        Text(verbatim: (parent.appending(path: name.isEmpty ? "…" : name).path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            panel.directoryURL = parent
                            if panel.runModal() == .OK, let url = panel.url { parent = url }
                        }
                    }
                }
            }
            .formStyle(.columns)
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled).lineLimit(6)
            }
            HStack {
                if cloning { ProgressView().controlSize(.small); Text("Cloning…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Clone") { Task { await clone() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(cloning || name.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func clone() async {
        let target = parent.appending(path: name, directoryHint: .isDirectory)
        guard !FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) else {
            problem = String(localized: "\(target.lastPathComponent) is already there: choose another folder.")
            return
        }
        cloning = true
        problem = nil
        let source = address.trimmingCharacters(in: .whitespaces)
        let (status, output) = await Task.detached { () -> (Int32, String) in
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/git")
            process.arguments = ["clone", "--", source, target.path(percentEncoded: false)]
            // No prompt for a password in a Terminal that isn't there: a private repository needs its credentials set up.
            process.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch { return (-1, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        cloning = false
        if status == 0 {
            dismiss()
            done(target)
        } else {
            problem = output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
