import AppKit
import CodeEditing
import Environments
import StudioArt
import SwiftUI

/// One file without its folder, as VS Code opens a file alone: the code editor and Save — no files panel, Git or runs.
/// Open Its Folder turns the window into the folder's.
struct SingleFileEditor: View {
    let url: URL
    var line: Int? = nil
    var close: (() -> Void)? = nil
    let openFolder: () -> Void
    @State private var marks = DebugMarks()
    @Environment(\.dismiss) private var dismiss
    @State private var buffer: FileBuffer?
    @State private var trashTarget: URL?
    @State private var confirmingFolder = false
    @State private var problem: String?

    /// Files past this are not opened as text: a log or a dump would freeze the editor.
    static let largest = 20_000_000

    private var isChanged: Bool { buffer?.isDirty == true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(verbatim: url.lastPathComponent).fontWeight(.semibold)
                    .lineLimit(1).truncationMode(.middle).help(Text(verbatim: url.lastPathComponent))
                if isChanged { Circle().fill(StudioColor.accent).frame(width: 7, height: 7).help("Not saved") }
                Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let buffer { LocalHistoryButton(buffer: buffer) }
                if let close {
                    if isChanged {
                        Button("Discard Changes", role: .destructive) { buffer?.stopAutoSave(); close() }
                            .disabled(buffer?.savingFile == true)
                    }
                    Button("Show in Finder", action: openFolder)
                    Button("Done", action: close).keyboardShortcut(.cancelAction).disabled(isChanged)
                } else {
                    Button("Open Its Folder") {
                        if isChanged { confirmingFolder = true } else { openFolder() }
                    }
                    .help("Open the folder this file is in: its files, Git, the terminal and runs")
                }
                Button("Save") { Task { await buffer?.save() } }
                    .keyboardShortcut("s")
                    .disabled(!isChanged || buffer?.savingFile == true || buffer?.externalChange != nil)
            }
            .contextMenu {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashTarget = url }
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
            } else if let buffer {
                if let error = buffer.errorMessage { Text(verbatim: error).foregroundStyle(StudioColor.failure) }
                if let change = buffer.externalChange {
                    HStack {
                        switch change {
                        case .conflict: DiskConflictView(buffer: buffer)
                        case .missing:
                            Text("The file was deleted or moved.")
                            Button("Recreate File") { Task { await buffer.save(resolving: change) } }
                        case .unreadable(let reason):
                            Text(verbatim: reason)
                            Button("Reload") { Task { await buffer.refresh() } }
                        }
                    }.padding(8).disabled(buffer.savingFile)
                }
                CodeEditorView(text: Binding(get: { buffer.text }, set: { buffer.text = $0 }), url: url,
                               marks: line == nil ? nil : marks, history: buffer.history,
                               saveFile: { if buffer.isDirty { Task { await buffer.save() } } })
                    .id(buffer.diskRevision)
                    .task {
                        if let line, line > 0 {
                            await Task.yield()
                            marks.reveal(line: line)
                        }
                    }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .modifier(EditorTrashDialog(target: $trashTarget) { _ in
            buffer?.stopAutoSave()
            if let close { close() } else { dismiss() }
        })
        .task(id: url) {
            if buffer?.url != url { load() }
            await buffer?.watchDisk()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            guard UserDefaults.standard.string(forKey: EditorSettings.Key.autoSave) == "focus", isChanged else { return }
            Task { await buffer?.saveOnFocusLoss() }
        }
        .onChange(of: confirmingFolder) { _, showing in buffer?.confirmingClose = showing }
        .dismissalConfirmationDialog("Save changes to \(url.lastPathComponent)?", shouldPresent: isChanged) {
            closeActions { if let close { close() } else { dismiss() } }
        }
        .confirmationDialog("Save changes to \(url.lastPathComponent)?", isPresented: $confirmingFolder) {
            closeActions(openFolder)
        }
    }

    @ViewBuilder private func closeActions(_ finish: @escaping () -> Void) -> some View {
        Button("Save") {
            Task { if let buffer, await buffer.save(), !buffer.isDirty { finish() } }
        }
        Button("Don’t Save", role: .destructive) { buffer?.stopAutoSave(); finish() }
            .disabled(buffer?.savingFile == true)
        Button("Cancel", role: .cancel) {}
    }

    private func load() {
        buffer = nil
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
            buffer = FileBuffer(url: url, text: string, host: LocalHost())
        } catch {
            problem = error.localizedDescription
        }
    }

}
