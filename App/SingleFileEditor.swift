import AppKit
import CodeEditing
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
                if let close {
                    if isChanged {
                        Button("Discard Changes", role: .destructive) { text = saved; close() }
                    }
                    Button("Show in Finder", action: openFolder)
                    Button("Done", action: close).keyboardShortcut(.cancelAction).disabled(isChanged)
                } else {
                    Button("Open Its Folder", action: openFolder)
                    .help("Open the folder this file is in: its files, Git, the terminal and runs")
                }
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
                CodeEditorView(text: $text, url: url, marks: line == nil ? nil : marks)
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
        .interactiveDismissDisabled(close != nil && isChanged)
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
