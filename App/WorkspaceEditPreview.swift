import AppKit
import Environments
import LanguageServers
import SwiftUI

private struct WorkspaceEditPreview: View {
    let changes: [WorkspaceChange]
    @State private var selected = 0
    var body: some View {
        let change = changes[selected]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if changes.count == 1 {
                    Text(verbatim: change.id).lineLimit(1).truncationMode(.middle).help(Text(verbatim: change.id))
                    Spacer(minLength: 4)
                } else {
                    Picker("File", selection: $selected) {
                        ForEach(changes.indices, id: \.self) { i in
                            Text(verbatim: changes[i].id).tag(i)
                        }
                    }.lineLimit(1).truncationMode(.middle)
                }
                Text(verbatim: "+\(change.diff.added)").foregroundStyle(.green)
                Text(verbatim: "−\(change.diff.removed)").foregroundStyle(.red)
            }
            DiffLines(diff: change.diff, colours: [:], wraps: true)
                .id(selected).background(.background, in: RoundedRectangle(cornerRadius: 6))
        }
        .frame(width: 610, height: changes.count == 1 && change.diff.lines.count < 8 ? 190 : 330)
    }
}

extension OpenFiles {
    @MainActor
    func reviewEdits(_ edits: [String: [LSPTextEdit]]) async -> Bool {
        let source = host
        func read(_ path: String) async throws -> String {
            if let buffer = buffer(URL(filePath: path)) { return buffer.text }
            let data = try await source.read(path)
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            return text
        }
        do {
            var changes: [WorkspaceChange] = []
            for path in edits.keys.sorted() {
                let before = try await read(path)
                if let change = WorkspaceChange(path: path, text: before, edits: edits[path] ?? []) { changes.append(change) }
            }
            guard !changes.isEmpty else { return true }
            let alert = NSAlert()
            alert.messageText = String(localized: "Review changes")
            alert.informativeText = String(localized: "Files affected: \(changes.count). Open files follow autosave settings. Closed files are written to disk.")
            let preview = NSHostingView(rootView: WorkspaceEditPreview(changes: changes))
            preview.frame.size = preview.fittingSize
            alert.accessoryView = preview
            alert.addButton(withTitle: String(localized: "Apply"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            func verify(_ change: WorkspaceChange) async throws {
                let latest = try await read(change.id)
                guard source.identity == host.identity, change.matches(latest) else {
                    throw HostFailure(String(localized: "A file changed during review. Request the edits again."))
                }
            }
            // Preflight the whole set before the first write. Verify again after each suspension.
            for change in changes.dropFirst() { try await verify(change) }
            for change in changes {
                try await verify(change)
                if let open = buffer(URL(filePath: change.id)) { open.text = change.after }
                else { try await source.write(Data(change.after.utf8), to: change.id) }
            }
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }
}
