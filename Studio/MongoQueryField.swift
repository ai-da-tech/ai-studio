import AppKit
import CodeEditing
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
                                .font(.code(-2, weight: .bold))
                                .foregroundStyle(color(item.role))
                                .frame(width: 14)
                            Text(verbatim: item.label)
                                .font(.code())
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
        let field = NSTextField(string: "")
        field.allowsEditingTextAttributes = false
        field.attributedStringValue = Self.coloured(text)
        field.placeholderString = prompt
        field.font = CodeFont.ns()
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
        if field.currentEditor() == nil, field.stringValue != text || field.attributedStringValue.length == 0 && !text.isEmpty {
            field.attributedStringValue = Self.coloured(text)
        }
    }

    static func coloured(_ text: String) -> NSAttributedString {
        let string = NSMutableAttributedString(string: text, attributes: [.font: CodeFont.ns(), .foregroundColor: NSColor.labelColor])
        for (range, color) in MongoPipelineEditor.runs(in: text) where NSMaxRange(range) <= string.length {
            string.addAttribute(.foregroundColor, value: color, range: range)
        }
        return string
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
            if let storage = editor.textStorage {
                storage.beginEditing()
                storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: storage.length))
                for (range, color) in MongoPipelineEditor.runs(in: storage.string) where NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.foregroundColor, value: color, range: range)
                }
                storage.endEditing()
            }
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

/// A pipeline, a stage's body, a document or a validator: several lines of mongosh, coloured as the documents view
/// colours values (`MongoSyntax`, `MongoValueColor`), in the editor's font; with completion when it has a kind.
struct MongoPipelineEditor: NSViewRepresentable {
    @Binding var text: String
    var kind: MongoCompletion.Kind? = .pipeline
    var fields: () -> [MongoCompletion.Field] = { [] }
    /// What comes before the text, for a stage's body: `[{ $match: `.
    var contextPrefix: () -> String = { "" }
    /// Puts the caret in it once it shows, for a page whose whole point is writing in it.
    var focused = false
    /// SQL instead of mongosh: coloured by the code editor's SQL grammar.
    var sql = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.string = text
        textView.font = CodeFont.ns()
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
        Self.highlight(textView, sql: sql)
        if focused {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard let window = textView.window, !(window.firstResponder is NSTextView) else { return }
                window.makeFirstResponder(textView)
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text, textView.window?.firstResponder !== textView {
            textView.string = text
            Self.highlight(textView, sql: sql)
        }
    }

    /// Colours the whole text again: a document, a pipeline or a statement is short enough for that on each change.
    static func highlight(_ textView: NSTextView, sql: Bool = false) {
        guard let storage = textView.textStorage else { return }
        let font = CodeFont.ns()
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: whole)
        for (range, color) in runs(in: storage.string, sql: sql) where NSMaxRange(range) <= storage.length {
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }
        storage.endEditing()
        textView.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
    }

    /// What to colour how: mongosh by `MongoSyntax`, SQL by the editor's tree-sitter grammar.
    static func runs(in text: String, sql: Bool = false) -> [(NSRange, NSColor)] {
        guard sql else { return MongoSyntax.tokens(in: text).map { ($0.range, color($0.role)) } }
        var result: [(NSRange, NSColor)] = []
        var start = 0
        let lines = SyntaxHighlighter.lines(of: text, url: URL(fileURLWithPath: "statement.sql"))
        for (line, piece) in zip(lines, text.split(separator: "\n", omittingEmptySubsequences: false)) {
            for run in line {
                result.append((NSRange(location: start + run.range.lowerBound, length: run.range.count), JetBrainsTheme.color(for: run.kind)))
            }
            start += piece.utf16.count + 1
        }
        return result
    }

    static func color(_ role: MongoSyntax.Role) -> NSColor {
        switch role {
        case .key: .labelColor
        // Operators are the language's words, as keywords are in the editor.
        case .operator: JetBrainsTheme.color(for: .keyword)
        case .value(let kind): MongoValueColor.ns(kind)
        case .comment: JetBrainsTheme.color(for: .comment)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MongoPipelineEditor
        let completion: MongoCompletionController?

        init(_ parent: MongoPipelineEditor) {
            self.parent = parent
            completion = parent.kind.map { MongoCompletionController(kind: $0, multiline: true) }
            super.init()
            completion?.fields = { [weak self] in self?.parent.fields() ?? [] }
            completion?.contextPrefix = { [weak self] in self?.parent.contextPrefix() ?? "" }
            completion?.changed = { [weak self] text in self?.parent.text = text }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            MongoPipelineEditor.highlight(textView, sql: parent.sql)
            completion?.textChanged(in: textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            completion?.hide()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            completion?.handle(selector, in: textView) ?? false
        }
    }
}

/// Read-only mongosh text — a document in the JSON view, a stage's output — in the editors' colours.
struct MongoCodeText: View {
    let text: String
    var delta: Double = 0

    var body: some View {
        Text(Self.attributed(text, delta: delta))
            .font(.code(delta))
    }

    static func attributed(_ text: String, delta: Double = 0) -> AttributedString {
        let ns = NSMutableAttributedString(string: text)
        for (range, color) in MongoPipelineEditor.runs(in: text) where NSMaxRange(range) <= ns.length {
            ns.addAttribute(.foregroundColor, value: color, range: range)
        }
        return (try? AttributedString(ns, including: \.appKit)) ?? AttributedString(text)
    }
}
