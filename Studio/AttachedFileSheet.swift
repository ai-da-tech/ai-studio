import AppKit
import StudioArt
import SwiftUI

/// A file attached to an automation, opened from its sheet: Markdown shown as it reads, and any text edited and saved
/// back where it lies — the scenario reads the file at each run, so a change counts from the next one (the user,
/// 2026-12-17: "приложенный файл сразу можно было просмотреть и отредактировать").
struct AttachedFileSheet: View {
    let path: String
    let close: () -> Void

    private enum Mode: Hashable { case preview, edit }
    @State private var mode: Mode
    @State private var saved: String?
    @State private var text = ""
    @State private var encoding: String.Encoding = .utf8
    @State private var problem: String?

    init(path: String, close: @escaping () -> Void) {
        self.path = path
        self.close = close
        var mode: Mode = Self.isMarkdown(path) ? .preview : .edit
        #if DEBUG
        // `-StudioAttachedFileMode edit` for screenshots of the editor.
        if UserDefaults.standard.string(forKey: "StudioAttachedFileMode") == "edit" { mode = .edit }
        #endif
        _mode = State(initialValue: mode)
    }

    private var url: URL { URL(filePath: (path as NSString).expandingTildeInPath) }
    private var changed: Bool { saved != nil && text != saved }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: url.lastPathComponent).font(.title3.weight(.semibold))
                    Text(verbatim: (url.deletingLastPathComponent().path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                if Self.isMarkdown(path), saved != nil {
                    Picker("Mode", selection: $mode) {
                        Text("Preview").tag(Mode.preview)
                        Text("Edit").tag(Mode.edit)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(20)
            Divider()
            Group {
                if saved == nil {
                    ContentUnavailableView("The file can’t be read", systemImage: "doc.questionmark", description: Text(verbatim: problem ?? ""))
                } else if mode == .preview {
                    ScrollView {
                        MarkdownText(text: text).padding(20)
                    }
                } else {
                    TextEditor(text: $text)
                        .font(.code())
                        .scrollContentBackground(.hidden)
                        .padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .disabled(saved == nil)
                if let problem, saved != nil {
                    Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2)
                } else if changed {
                    Text("Read at the automation’s next run").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(changed ? "Cancel" : "Close", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { if save() { close() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!changed)
            }
            .padding(16)
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 520, idealHeight: 640)
        .onAppear(perform: load)
    }

    private func load() {
        do {
            var used: String.Encoding = .utf8
            text = try String(contentsOf: url, usedEncoding: &used)
            encoding = used
            saved = text
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Written in the file's own encoding, all at once, so a run reading it meanwhile sees the old text or the new.
    private func save() -> Bool {
        do {
            try text.write(to: url, atomically: true, encoding: encoding)
            saved = text
            problem = nil
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    static func isMarkdown(_ path: String) -> Bool {
        ["md", "markdown", "mdown"].contains((path as NSString).pathExtension.lowercased())
    }
}
