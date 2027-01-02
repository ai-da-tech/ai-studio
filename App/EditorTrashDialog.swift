import CodeEditing
import SwiftUI

struct EditorTrashDialog: ViewModifier {
    @Binding var target: URL?
    var enabled = true
    let didTrash: (LocalTrashTarget) -> Void
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(Text("Move “\(target?.lastPathComponent ?? "")” to the Trash?"),
                                isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
                                presenting: target) { url in
                Button("Move to Trash", role: .destructive) { move(url) }
                Button("Cancel", role: .cancel) {}
            } message: { url in
                Text(verbatim: url.path(percentEncoded: false))
            }
            .alert("File Actions", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(verbatim: problem ?? "") }
    }

    private func move(_ url: URL) {
        guard enabled, url.isFileURL, url.pathComponents.count > 1 else { return }
        let item = LocalTrashTarget(url)
        guard !FileBuffer.hasPendingEdits(in: item) else {
            problem = String(localized: "Save all changes before moving this item to the Trash.")
            return
        }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            #if EDITOR_ONLY
            let recent = RecentFolders.shared
            for path in recent.folders.filter(item.includes) { recent.forget(path) }
            #endif
            didTrash(item)
        } catch { problem = error.localizedDescription }
    }
}
