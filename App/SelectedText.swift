import AppKit

/// The text selected in the window, whatever view holds it — a SwiftUI text with selection on gives no other way
/// to it: the focused view copies it, and the clipboard is put back as it was.
@MainActor
enum SelectedText {
    static func grab() -> String? {
        let board = NSPasteboard.general
        let saved: [NSPasteboardItem] = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        let before = board.changeCount
        guard NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil), board.changeCount != before else { return nil }
        let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        board.clearContents()
        if !saved.isEmpty { board.writeObjects(saved) }
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}
