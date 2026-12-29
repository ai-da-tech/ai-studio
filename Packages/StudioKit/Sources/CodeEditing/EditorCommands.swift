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
    weak var marks: DebugMarks?
    private var secondary: Any?
    private var zoomDelta: CGFloat = 0
    var keymap = EditorKeymap()
    var ext = ""
    private var expansions: [(before: NSRange, after: NSRange)] = []
    var save: (() -> Void)?
    var close: (() -> Void)?
    var find: (() -> Void)?
    private var monitor: Any?

    func prepareCoordinator(controller: TextViewController) {}

    func controllerDidAppear(controller: TextViewController) {
        let view = controller.textView!
        if view.isEditable { history?.attach(view) }
        guard monitor == nil else { return }
        marks?.runEditorAction = { [weak self, weak controller] action in
            guard let self, let controller else { return }
            _ = self.run(action, in: controller)
        }
        secondary = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown, .scrollWheel]) { [weak self, weak view] event in
            if event.type == .leftMouseDown && event.modifierFlags.intersection([.command, .option, .control, .shift]) != .command { return event }
            if event.type == .scrollWheel && !event.modifierFlags.contains(.command) { return event }
            let handled = MainActor.assumeIsolated {
                guard let view, let window = view.window, window == event.window,
                      !view.isHiddenOrHasHiddenAncestor, let self,
                      let hit = window.contentView?.hitTest(event.locationInWindow), hit === view || hit.isDescendant(of: view) else { return false }
                if event.type == .scrollWheel {
                    if event.phase == .began { self.zoomDelta = 0 }
                    guard event.momentumPhase.isEmpty else { return true }
                    self.zoomDelta += event.scrollingDeltaY
                    if abs(self.zoomDelta) >= (event.hasPreciseScrollingDeltas ? 14 : 1) {
                        let defaults = UserDefaults.standard
                        let key = EditorSettings.Key.fontSize
                        let size = defaults.object(forKey: key) as? Double ?? EditorSettings.Defaults.fontSize
                        defaults.set(min(24, max(9, size + (self.zoomDelta > 0 ? 1 : -1))), forKey: key)
                        self.zoomDelta = 0
                    }
                    return true
                }
                let point = view.convert(event.locationInWindow, from: nil)
                if event.type == .leftMouseDown {
                    guard let offset = view.layoutManager.textOffsetAtPoint(point),
                          let row = view.layoutManager.textLineForOffset(offset),
                          let actions = self.marks?.navigationItems?(row.index, offset - row.range.location),
                          !actions.isEmpty else { return false }
                    let menu = NSMenu()
                    menu.items = actions
                    NSMenu.popUpContextMenu(menu, with: event, for: view)
                    return true
                }
                guard let items = self.marks?.contextItems, let menu = view.menu(for: event) else { return false }
                guard let line = view.layoutManager.textLineForPosition(point.y)?.index else { return false }
                var extra = items(line)
                if let offset = view.layoutManager.textOffsetAtPoint(point),
                   let row = view.layoutManager.textLineForOffset(offset),
                   let navigation = self.marks?.navigationItems?(row.index, offset - row.range.location),
                   !navigation.isEmpty {
                    extra = navigation + [.separator()] + extra
                }
                guard !extra.isEmpty else { return false }
                menu.addItem(.separator())
                for item in extra { menu.addItem(item) }
                NSMenu.popUpContextMenu(menu, with: event, for: view)
                return true
            }
            return handled ? nil : event
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view, weak controller] event in
            let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
            guard !flags.isEmpty || event.modifierFlags.contains(.function) else { return event }
            let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let code = event.keyCode
            let number = event.windowNumber
            let handled = MainActor.assumeIsolated {
                guard let self, let view, let window = view.window, window.windowNumber == number,
                      window.firstResponder === view, !view.isHiddenOrHasHiddenAncestor else { return false }
                let key = Self.key(characters, code: code)
                if !view.hasMarkedText(), let controller, let action = self.keymap.action(for: .eventKey(event)) {
                    return self.run(action, in: controller)
                }
                guard flags == .command || flags == [.command, .shift] else { return false }
                // CodeEdit handles Latin ⌘F itself.
                guard characters != "f" else { return false }
                return self.perform(key, shifted: flags.contains(.shift), in: view)
            }
            return handled ? nil : event
        }
    }

    static func key(_ characters: String, code: UInt16) -> String {
        guard let letter = characters.first, letter.isLetter, !letter.isASCII else { return characters }
        return [0: "a", 2: "d", 3: "f", 6: "z", 7: "x", 8: "c", 9: "v", 1: "s", 13: "w"][code] ?? characters
    }

    func perform(_ command: LineCommand, in controller: TextViewController) -> Bool {
        guard let view = controller.textView, view.isEditable, !view.hasMarkedText(),
              controller.cursorPositions.count == 1, let cursor = controller.cursorPositions.first else { return false }
        guard let edit = command.edit(view.textStorage.mutableString, selection: cursor.range) else { return true }
        return apply(edit, controller)
    }

    func run(_ action: EditorAction, in controller: TextViewController) -> Bool {
        guard let view = controller.textView, !view.hasMarkedText(), let first = controller.cursorPositions.first else { return false }
        if action == .selectLine { view.selectLine(nil); return true }
        if action == .selectWord || action == .toggleCase {
            guard controller.cursorPositions.count == 1, action == .selectWord || view.isEditable else { return false }
            if first.range.length == 0 { view.selectWord(nil) }
            if action == .selectWord { return true }
        }
        if let command = LineCommand(rawValue: action.rawValue) { return perform(command, in: controller) }
        let text = view.textStorage.mutableString
        let range = first.range
        func select(_ ranges: [NSRange]) {
            controller.setCursorPositions(ranges.map { CursorPosition(range: $0) }, scrollToVisible: true)
        }
        switch action {
        case .nextMatch, .allMatches:
            if range.length == 0 {
                view.selectWord(nil)
                if action == .nextMatch { return true }
            }
            let selections = controller.cursorPositions.map(\.range)
            let hits = SmartEditing.occurrences(text, selections: selections, all: action == .allMatches)
            if !hits.isEmpty { select(hits) }
        case .expand:
            guard controller.cursorPositions.count == 1 else { return false }
            if expansions.last?.after != range { expansions.removeAll() }
            if range.length == 0 { view.selectWord(nil) }
            let next = controller.cursorPositions.first?.range ?? range
            let expanded = next == range ? SmartEditing.expanded(text, range) : next
            if expanded != range { expansions.append((range, expanded)); select([expanded]) }
        case .shrink:
            if let last = expansions.last, last.after == range { expansions.removeLast(); select([last.before]) }
        case .deleteWordEnd where view.isEditable: view.deleteWordForward(nil)
        case .moveScopeUp, .moveScopeDown, .join, .blockComment, .smartPaste, .finish:
            guard view.isEditable, controller.cursorPositions.count == 1 else { return false }
            let paste = action == .smartPaste ? NSPasteboard.general.string(forType: .string) : nil
            if let edit = SmartEditing.edit(action, text: text, selection: range, ext: ext, paste: paste) {
                return apply(edit, controller)
            }
            NSSound.beep()
        default: return false
        }
        return true
    }

    private func apply(_ edit: LineCommand.Edit, _ controller: TextViewController) -> Bool {
        guard let view = controller.textView else { return false }
        // Keep a command separate from adjacent typing in CodeEdit's undo history.
        let undo = view.undoManager
        undo?.beginUndoGrouping()
        view.replaceCharacters(in: edit.range, with: edit.replacement)
        undo?.endUndoGrouping()
        controller.setCursorPositions([CursorPosition(range: edit.selection)], scrollToVisible: true)
        return true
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
        expansions.removeAll()
        if controller.textView.isEditable { history?.edited(controller.textView) }
    }

    func controllerDidDisappear(controller: TextViewController) { destroy() }

    func destroy() {
        if let secondary { NSEvent.removeMonitor(secondary) }
        secondary = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
