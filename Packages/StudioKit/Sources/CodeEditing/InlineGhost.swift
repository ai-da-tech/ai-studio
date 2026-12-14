import AppKit
import CodeEditSourceEditor
import CodeEditTextView

/// What the model is asked to fill in: the file around the cursor.
public struct InlineRequest: Sendable {
    public let fileName: String
    public let prefix: String
    public let suffix: String
}

/// AI suggestions as you type, in grey after the cursor, as Copilot shows them: asked after a pause where the rest of
/// the line is empty, taken with Tab, gone with Esc or a move of the cursor; typing what it says shortens it.
/// AI Studio sets `EditorLanguage.suggestInline`; the editor alone has none.
@MainActor
final class InlineGhost {
    weak var language: EditorLanguage?
    private var asking: Task<Void, Never>?
    private var labels: [NSTextField] = []
    /// The suggestion shown and where: the offset it starts at.
    private(set) var text: String?
    private var offset = 0
    private var expectedLength = 0
    private var keyMonitor: Any?

    var isShown: Bool { text != nil }

    /// After the text changed: typing what the suggestion says keeps the rest; anything else hides it and asks anew
    /// after a pause.
    func textChanged(_ controller: TextViewController) {
        let content = controller.text as NSString
        guard let cursor = controller.cursorPositions.first?.range, cursor.length == 0 else { return hide() }
        if let shown = text, cursor.location > offset, content.length == expectedLength + (cursor.location - offset) {
            let typed = content.substring(with: NSRange(location: offset, length: cursor.location - offset))
            if shown.hasPrefix(typed), typed.count < shown.count {
                show(String(shown.dropFirst(typed.count)), at: cursor.location, in: controller)
                return
            }
        }
        hide()
        ask(controller)
    }

    /// The cursor moved by itself, not by typing: the suggestion no longer fits.
    func selectionChanged(_ controller: TextViewController) {
        guard let shown = text, let cursor = controller.cursorPositions.first?.range else { return }
        if cursor.location != offset || cursor.length != 0 || shown.isEmpty { hide() }
    }

    private func ask(_ controller: TextViewController) {
        asking?.cancel()
        guard let suggest = EditorLanguage.suggestInline, UserDefaults.standard.bool(forKey: EditorLanguage.inlineKey) else { return }
        let content = controller.text as NSString
        guard let cursor = controller.cursorPositions.first?.range.location, cursor <= content.length else { return }
        // Only at the end of a line — what follows on it is nothing or closing brackets — and after something typed.
        let lineEnd = content.lineRange(for: NSRange(location: cursor, length: 0))
        let rest = content.substring(with: NSRange(location: cursor, length: max(lineEnd.location + lineEnd.length - cursor, 0)))
        guard rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ")]}\"';,"))).isEmpty else { return }
        let lineStart = lineEnd.location
        guard cursor > lineStart, !content.substring(with: NSRange(location: lineStart, length: cursor - lineStart)).trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let before = content.substring(with: NSRange(location: max(0, cursor - 6000), length: min(cursor, 6000)))
        let after = content.substring(with: NSRange(location: cursor, length: min(content.length - cursor, 2000)))
        let name = language?.fileName ?? ""
        let length = content.length
        asking = Task { [weak self, weak controller] in
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            guard let answer = await suggest(InlineRequest(fileName: name, prefix: before, suffix: after)), !Task.isCancelled,
                  let self, let controller else { return }
            // Still where it was asked, with nothing typed since.
            guard (controller.text as NSString).length == length, controller.cursorPositions.first?.range == NSRange(location: cursor, length: 0) else { return }
            let cleaned = Self.cleaned(answer, after: before)
            guard !cleaned.isEmpty else { return }
            self.show(cleaned, at: cursor, in: controller)
        }
    }

    /// A model's answer as text to put in: no fences, no repeat of the line already typed, at most a dozen lines.
    nonisolated static func cleaned(_ answer: String, after prefix: String) -> String {
        var lines = answer.components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        if lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true { lines.removeLast() }
        var text = lines.prefix(12).joined(separator: "\n")
        // A model that starts again from the line's beginning: only what comes after the typed part.
        let current = prefix.components(separatedBy: "\n").last ?? ""
        let typed = String(current.drop { $0 == " " || $0 == "\t" })
        let answered = String(text.drop { $0 == " " || $0 == "\t" })
        if !typed.trimmingCharacters(in: .whitespaces).isEmpty, answered.hasPrefix(typed) {
            text = String(answered.dropFirst(typed.count))
        }
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    private func show(_ suggestion: String, at location: Int, in controller: TextViewController) {
        removeLabels()
        guard let textView = controller.textView, let caret = textView.layoutManager.rectForOffset(location) else { return }
        text = suggestion
        offset = location
        expectedLength = (controller.text as NSString).length
        let lines = suggestion.components(separatedBy: "\n")
        let content = controller.text as NSString
        let lineStart = content.lineRange(for: NSRange(location: location, length: 0)).location
        let left = textView.layoutManager.rectForOffset(lineStart)?.minX ?? caret.minX
        func label(_ string: String, x: CGFloat, y: CGFloat) -> NSTextField {
            let field = NSTextField(labelWithString: string)
            field.font = controller.font
            field.textColor = .tertiaryLabelColor
            field.isSelectable = false
            field.sizeToFit()
            field.frame.origin = NSPoint(x: x, y: y)
            textView.addSubview(field)
            return field
        }
        labels.append(label(lines[0], x: caret.minX, y: caret.minY))
        if lines.count > 1 {
            let rest = label(lines.dropFirst().joined(separator: "\n"), x: left, y: caret.maxY)
            labels.append(rest)
        }
        watchKeys()
    }

    /// Puts the suggestion in, the cursor after it.
    func accept() {
        guard let suggestion = text, let controller = language?.controller else { return }
        let at = offset
        hide()
        controller.textView.replaceCharacters(in: NSRange(location: at, length: 0), with: suggestion)
        controller.setCursorPositions([CursorPosition(range: NSRange(location: at + (suggestion as NSString).length, length: 0))])
    }

    func hide() {
        text = nil
        removeLabels()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func stop() {
        asking?.cancel()
        hide()
    }

    private func removeLabels() {
        for label in labels { label.removeFromSuperview() }
        labels = []
    }

    /// Tab takes it and Esc drops it, while it shows and the completion list doesn't.
    private func watchKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let (code, flags, window) = (event.keyCode, event.modifierFlags.intersection([.command, .shift, .option, .control]), event.windowNumber)
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isShown, let language = self.language, let controller = language.controller,
                      controller.textView.window?.windowNumber == window, controller.textView.window?.firstResponder === controller.textView,
                      !language.isListOpen else { return false }
                if code == 48, flags.isEmpty {
                    self.accept()
                    return true
                }
                if code == 53 { self.hide() }
                return false
            }
            return handled ? nil : event
        }
    }
}
