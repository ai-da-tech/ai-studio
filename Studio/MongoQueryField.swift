import AppKit
import Databases
import StudioArt
import SwiftUI

/// Completion as the mongo-compass extension has it in its query bar and pipeline editor: a list under the caret
/// that opens as a key, a value or a stage is begun, ↑↓ to move, ↩ or ⇥ to take, ⎋ to close or to open it again;
/// what is taken goes in where the caret is, and the caret lands in the hole it leaves (`field: |`, `"$|"`), where
/// the list opens again with what fits there.
@MainActor
final class MongoCompletionController {
    let kind: MongoCompletion.Kind
    var fields: () -> [MongoCompletion.Field] = { [] }
    /// Text that comes before the edited text when working out where the caret is, such as `[{ $group: ` for a
    /// stage's body.
    var contextPrefix: () -> String = { "" }
    /// After a completion changed the text: the binding is told.
    var changed: (String) -> Void = { _ in }
    private let list = MongoCompletionList()
    private var panel: NSPanel?
    private weak var textView: NSTextView?
    private var multiline: Bool

    init(kind: MongoCompletion.Kind, multiline: Bool) {
        self.kind = kind
        self.multiline = multiline
        list.accept = { [weak self] index in self?.accept(index) }
    }

    var isShown: Bool { panel?.isVisible == true }

    /// After the user typed: opens, narrows or closes the list.
    func textChanged(in textView: NSTextView) {
        self.textView = textView
        let (text, caret) = prefixed(textView)
        guard MongoCompletion.opensByItself(kind, text: text, caret: caret) else {
            hide()
            return
        }
        show(in: textView, auto: false)
    }

    /// ⎋ with the list closed, or ⌃Space: everything that fits here.
    func show(in textView: NSTextView, auto: Bool) {
        self.textView = textView
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return hide() }
        let (text, caret) = prefixed(textView)
        let items = MongoCompletion.suggestions(kind, text: text, caret: caret, fields: fields(), auto: auto)
        guard !items.isEmpty else { return hide() }
        list.items = items
        list.selected = 0
        place(in: textView, count: items.count)
    }

    func hide() {
        panel?.orderOut(nil)
        if let panel { panel.parent?.removeChildWindow(panel) }
    }

    /// The text view's commands while the list is open: moving in it, taking, closing. True when handled.
    func handle(_ selector: Selector, in textView: NSTextView) -> Bool {
        self.textView = textView
        if !isShown {
            if selector == #selector(NSResponder.complete(_:)) || selector == #selector(NSResponder.cancelOperation(_:)) {
                show(in: textView, auto: false)
                return isShown
            }
            return false
        }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            list.selected = (list.selected + 1) % list.items.count
        case #selector(NSResponder.moveUp(_:)):
            list.selected = (list.selected - 1 + list.items.count) % list.items.count
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            accept(list.selected)
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            hide()
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)),
             #selector(NSResponder.moveToBeginningOfLine(_:)), #selector(NSResponder.moveToEndOfLine(_:)):
            hide()
            return false
        default:
            return false
        }
        return true
    }

    private func accept(_ index: Int) {
        guard let textView, list.items.indices.contains(index) else { return }
        let prefix = contextPrefix()
        let prefixLength = prefix.utf16.count
        let (text, caret) = prefixed(textView)
        let applied = MongoCompletion.apply(list.items[index], kind: kind, to: text, caret: caret, multiline: multiline)
        let units = Array(applied.text.utf16)
        let result = String(decoding: units.dropFirst(prefixLength), as: UTF16.self)
        hide()
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        if textView.shouldChangeText(in: whole, replacementString: result) {
            textView.replaceCharacters(in: whole, with: result)
            textView.didChangeText()
        }
        textView.setSelectedRange(NSRange(location: max(0, applied.caret - prefixLength), length: 0))
        changed(result)
        if applied.leavesHole { show(in: textView, auto: true) }
    }

    private func prefixed(_ textView: NSTextView) -> (String, Int) {
        let prefix = contextPrefix()
        return (prefix + textView.string, prefix.utf16.count + textView.selectedRange().location)
    }

    private func place(in textView: NSTextView, count: Int) {
        guard let window = textView.window else { return }
        let panel = self.panel ?? makePanel()
        let (text, caret) = prefixed(textView)
        _ = text
        // Under the start of the word being completed.
        let prefixLength = contextPrefix().utf16.count
        var wordStart = caret - prefixLength
        let units = Array(textView.string.utf16)
        while wordStart > 0, wordStart <= units.count, MongoCompletion.isWordUnit(units[wordStart - 1]) { wordStart -= 1 }
        var actual = NSRange()
        let rect = textView.firstRect(forCharacterRange: NSRange(location: max(0, wordStart), length: 0), actualRange: &actual)
        let height = CGFloat(min(count, 10)) * 22 + 8
        let width: CGFloat = 420
        var origin = NSPoint(x: rect.minX - 6, y: rect.minY - height - 2)
        if let screen = window.screen?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX), screen.maxX - width)
            if origin.y < screen.minY { origin.y = rect.maxY + 2 }
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hidesOnDeactivate = true
        let host = NSHostingView(rootView: MongoCompletionListView(list: list))
        host.wantsLayer = true
        panel.contentView = host
        self.panel = panel
        return panel
    }
}

extension MongoCompletion {
    static func isWordUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36 || unit == 46 || unit == 45
    }
}

@MainActor
@Observable
final class MongoCompletionList {
    var items: [MongoCompletion.Suggestion] = []
    var selected = 0
    var accept: (Int) -> Void = { _ in }
}

/// The open list: a mark of what each is — a field, an operator, a value — its name, and what it does.
private struct MongoCompletionListView: View {
    let list: MongoCompletionList

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                        HStack(spacing: 8) {
                            Text(verbatim: mark(item.role))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(color(item.role))
                                .frame(width: 14)
                            Text(verbatim: item.label)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(verbatim: item.detail)
                                .font(.caption)
                                .foregroundStyle(index == list.selected ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(index == list.selected ? StudioColor.accent.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                        .onTapGesture { list.accept(index) }
                        .id(index)
                    }
                }
                .padding(4)
            }
            .scrollIndicators(.never)
            .onChange(of: list.selected) { proxy.scrollTo(list.selected) }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
    }

    private func mark(_ role: MongoCompletion.Suggestion.Role) -> String {
        switch role {
        case .field: "◆"
        case .operator: "$"
        case .value: "·"
        }
    }

    private func color(_ role: MongoCompletion.Suggestion.Role) -> Color {
        switch role {
        case .field: .blue
        case .operator: .purple
        case .value: .orange
        }
    }
}

/// A one-line query field — Filter, Project, Sort — with completion; ↩ runs the query when the list is closed.
struct MongoQueryField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let kind: MongoCompletion.Kind
    let fields: () -> [MongoCompletion.Field]
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = prompt
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        #if DEBUG
        // `-StudioMongoComplete YES` opens the Filter's list at the end of its text, for screenshots.
        if kind == .filter, UserDefaults.standard.bool(forKey: "StudioMongoComplete") {
            let completion = context.coordinator.completion
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                guard field.window?.makeFirstResponder(field) == true, let editor = field.currentEditor() as? NSTextView else { return }
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                completion.show(in: editor, auto: false)
            }
        }
        #endif
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MongoQueryField
        let completion: MongoCompletionController

        init(_ parent: MongoQueryField) {
            self.parent = parent
            completion = MongoCompletionController(kind: parent.kind, multiline: false)
            super.init()
            completion.fields = { [weak self] in self?.parent.fields() ?? [] }
            completion.changed = { [weak self] text in self?.parent.text = text }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, let editor = field.currentEditor() as? NSTextView else { return }
            parent.text = field.stringValue
            completion.textChanged(in: editor)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            completion.hide()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if completion.handle(selector, in: textView) { return true }
            if selector == #selector(NSResponder.insertNewline(_:)) {
                parent.text = textView.string
                parent.submit()
                return true
            }
            return false
        }
    }
}

/// A pipeline or a stage's body, several lines, with completion.
struct MongoPipelineEditor: NSViewRepresentable {
    @Binding var text: String
    var kind: MongoCompletion.Kind = .pipeline
    let fields: () -> [MongoCompletion.Field]
    /// What comes before the text, for a stage's body: `[{ $match: `.
    var contextPrefix: () -> String = { "" }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.string = text
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text, textView.window?.firstResponder !== textView { textView.string = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MongoPipelineEditor
        let completion: MongoCompletionController

        init(_ parent: MongoPipelineEditor) {
            self.parent = parent
            completion = MongoCompletionController(kind: parent.kind, multiline: true)
            super.init()
            completion.fields = { [weak self] in self?.parent.fields() ?? [] }
            completion.contextPrefix = { [weak self] in self?.parent.contextPrefix() ?? "" }
            completion.changed = { [weak self] text in self?.parent.text = text }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            completion.textChanged(in: textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            completion.hide()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            completion.handle(selector, in: textView)
        }
    }
}
