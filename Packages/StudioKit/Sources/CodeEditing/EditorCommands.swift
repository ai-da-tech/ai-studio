import AppKit
@preconcurrency import CodeEditSourceEditor
import CodeEditTextView

/// SourceEditor clears its initial undo manager while installing the text storage.
/// Attach the buffer's manager only after that installation.
@MainActor
public final class EditorHistory {
    let manager = CEUndoManager()
    private var snapshot: String?

    public init() {}

    func attach(_ view: TextView) {
        if let snapshot, !view.string.utf8.elementsEqual(snapshot.utf8) { manager.clearStack() }
        snapshot = view.string
        view.setUndoManager(manager)
    }

    func edited(_ view: TextView) {
        snapshot = view.string
        view.setUndoManager(manager)
    }
}

@MainActor
final class EditorCommandCoordinator: @preconcurrency TextViewCoordinator {
    var history: EditorHistory?
    var save: (() -> Void)?
    var close: (() -> Void)?
    var find: (() -> Void)?
    private var monitor: Any?

    func prepareCoordinator(controller: TextViewController) {}

    func controllerDidAppear(controller: TextViewController) {
        let view = controller.textView!
        if view.isEditable { history?.attach(view) }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
            let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
            guard flags == .command || flags == [.command, .shift] else { return event }
            let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let code = event.keyCode
            let number = event.windowNumber
            let handled = MainActor.assumeIsolated {
                guard let self, let view, let window = view.window, window.windowNumber == number,
                      window.firstResponder === view, !view.isHiddenOrHasHiddenAncestor else { return false }
                // CodeEdit handles Latin ⌘F itself.
                guard characters != "f" else { return false }
                return self.perform(Self.key(characters, code: code), shifted: flags.contains(.shift), in: view)
            }
            return handled ? nil : event
        }
    }

    static func key(_ characters: String, code: UInt16) -> String {
        guard let letter = characters.first, letter.isLetter, !letter.isASCII else { return characters }
        return [0: "a", 3: "f", 6: "z", 7: "x", 8: "c", 9: "v", 1: "s", 13: "w"][code] ?? characters
    }

    func perform(_ key: String, shifted: Bool, in view: TextView) -> Bool {
        guard !shifted || key == "z" else { return false }
        switch key {
        case "z" where view.isEditable:
            history?.attach(view)
            if shifted { view.undoManager?.redo() } else { view.undoManager?.undo() }
        case "a": view.selectAll(nil)
        case "c": view.copy(view)
        case "x" where view.isEditable:
            if view.selectionManager.textSelections.contains(where: { $0.range.length > 0 }) { view.cut(view) }
        case "v" where view.isEditable: view.paste(view)
        case "s" where save != nil: save?()
        case "w" where close != nil: close?()
        case "f" where find != nil: find?()
        default: return false
        }
        return true
    }

    func textViewDidChangeText(controller: TextViewController) {
        if controller.textView.isEditable { history?.edited(controller.textView) }
    }

    func controllerDidDisappear(controller: TextViewController) { destroy() }

    func destroy() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
