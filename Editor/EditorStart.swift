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
                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 10) {
                        heading("Get Started")
                        action("New File…", symbol: "doc.badge.plus", shortcut: "⌘N", run: newFile)
                        action("Open…", symbol: "doc", shortcut: "⌘O", run: chooseAnything)
                        action("Open Folder…", symbol: "folder", shortcut: nil, run: chooseFolder)
                        action("Clone Git Repository…", symbol: "arrow.down.circle", shortcut: nil, run: clone)
                    }
                    .frame(width: 260, alignment: .leading)
                    VStack(alignment: .leading, spacing: 10) {
                        heading("Recent")
                        if recent.folders.isEmpty {
                            Text("Folders and files you open show here.").foregroundStyle(.secondary)
                        }
                        ForEach(recent.folders.prefix(12), id: \.self) { url in recentRow(url) }
                    }
                    .frame(maxWidth: 460, alignment: .leading)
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
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first else { return false }
            open(first)
            for other in urls.dropFirst() { openWindow(value: other) }
            return true
        }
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
                Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open in New Window") { openWindow(value: url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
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

/// One file without its folder, as VS Code opens a file alone: the code editor and Save — no files panel, Git or runs.
/// Open Its Folder turns the window into the folder's.
struct SingleFileEditor: View {
    let url: URL
    let openFolder: () -> Void
    @State private var text = ""
    @State private var saved = ""
    @State private var problem: String?
    @State private var loaded = false

    /// Files past this are not opened as text: a log or a dump would freeze the editor.
    static let largest = 20_000_000

    private var isChanged: Bool { loaded && text != saved }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(verbatim: url.lastPathComponent).fontWeight(.semibold)
                if isChanged { Circle().fill(.secondary).frame(width: 7, height: 7).help("Not saved") }
                Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Open Its Folder", action: openFolder)
                    .help("Open the folder this file is in: its files, Git, the terminal and runs")
                Button("Save") { save() }
                    .keyboardShortcut("s")
                    .disabled(!isChanged)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .frame(height: 38)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let problem {
                ContentUnavailableView {
                    Label(url.lastPathComponent, systemImage: "doc.questionmark")
                } description: {
                    Text(verbatim: problem)
                } actions: {
                    Button("Open in Its App") { NSWorkspace.shared.open(url) }
                }
            } else if loaded {
                CodeEditorView(text: $text, url: url)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) { load() }
        // Closing the window keeps what was typed, as the folder's editor does with its files.
        .onDisappear { if isChanged { save() } }
    }

    private func load() {
        loaded = false
        problem = nil
        do {
            let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= Self.largest else {
                problem = String(localized: "It's \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)): too large to edit here.")
                return
            }
            let data = try Data(contentsOf: url)
            guard let string = String(data: data, encoding: .utf8) else {
                problem = String(localized: "It isn't text in UTF-8.")
                return
            }
            text = string
            saved = string
            loaded = true
        } catch {
            problem = error.localizedDescription
        }
    }

    private func save() {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            saved = text
        } catch {
            NSAlert(error: error).runModal()
        }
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
