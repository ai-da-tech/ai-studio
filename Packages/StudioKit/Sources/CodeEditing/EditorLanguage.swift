import AppKit
import CodeEditSourceEditor
import CodeEditTextView
import SwiftUI

/// A completion a language server offers, as the editor shows and inserts it.
public struct EditorCompletion: Sendable, Equatable {
    public let label: String
    public let detail: String?
    public let documentation: String?
    public let insert: String
    /// LSP's CompletionItemKind.
    public let kind: Int

    public init(label: String, detail: String?, documentation: String?, insert: String, kind: Int) {
        self.label = label
        self.detail = detail
        self.documentation = documentation
        self.insert = insert
        self.kind = kind
    }
}

/// A quick fix or refactoring the server offers, and what makes it.
public struct EditorFix: Sendable {
    public let title: String
    public let isPreferred: Bool
    public let apply: @Sendable @MainActor () async -> Void

    public init(title: String, isPreferred: Bool, apply: @escaping @Sendable @MainActor () async -> Void) {
        self.title = title
        self.isPreferred = isPreferred
        self.apply = apply
    }
}

/// A place in a file: 0-based line and UTF-16 column, as language servers count.
public struct EditorLocation: Sendable, Equatable {
    public let path: String
    public let line: Int
    public let character: Int

    public init(path: String, line: Int, character: Int) {
        self.path = path
        self.line = line
        self.character = character
    }
}

/// An error, warning or note a language server or linter reports on a range of the file.
public struct EditorProblem: Sendable, Equatable, Hashable {
    public enum Severity: Int, Sendable, Comparable {
        case error = 1, warning, information, hint
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let start: (line: Int, character: Int)
    public let end: (line: Int, character: Int)
    public let severity: Severity
    public let message: String

    public init(start: (line: Int, character: Int), end: (line: Int, character: Int), severity: Severity, message: String) {
        self.start = start
        self.end = end
        self.severity = severity
        self.message = message
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.severity == rhs.severity && lhs.message == rhs.message
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(start.line)
        hasher.combine(start.character)
        hasher.combine(message)
    }
}

/// What a language server gives the editor for one file: completions as you type (and on ⌃Space), ⌘-click to a
/// definition, and problems underlined with a mark by the line number. The app fills in the closures.
@MainActor
public final class EditorLanguage: CodeSuggestionDelegate, @preconcurrency JumpToDefinitionDelegate {
    public var triggerCharacters: Set<String> = ["."]
    /// Completions at a 0-based line and UTF-16 column.
    public var complete: (Int, Int) async -> [EditorCompletion] = { _, _ in [] }
    public var define: (Int, Int) async -> [EditorLocation] = { _, _ in [] }
    /// What the server says about the code at a position: its type, signature, documentation.
    public var hover: (Int, Int) async -> String? = { _, _ in nil }
    /// Fixes for what is at a 0-based line and column: their titles, and what applies each.
    public var fixes: (Int, Int) async -> [EditorFix] = { _, _ in [] }
    /// Brings the server up to the editor's text before a question: typing sends it only after a pause, and a
    /// completion asked on the old text answers for the old text.
    public var sync: (String) async -> Void = { _ in }
    /// Opens a definition, in this file or another.
    public var open: (EditorLocation) -> Void = { _ in }
    /// The file's problems; underlined, and marked by their lines through `marks`.
    public var problems: [EditorProblem] = [] {
        didSet { if problems != oldValue { showProblems() } }
    }
    public weak var marks: DebugMarks?

    weak var controller: TextViewController?
    private var offered: [EditorCompletion] = []
    /// Where the word being completed starts, as a UTF-16 offset.
    private var anchor: Int?


    public init() { SuggestionHighlight.install() }

    /// The cursor's 0-based line and UTF-16 column, for renaming the symbol there.
    public var cursor: (line: Int, character: Int)? {
        guard let controller, let offset = controller.cursorPositions.first?.range.location else { return nil }
        return Self.lineAndCharacter(of: offset, in: controller.text as NSString)
    }

    /// Shows the fixes for the cursor's place as a menu at the cursor (⌥⏎).
    /// Opens the completions at the cursor, as Escape does in the editor. ⌃Space does too, but macOS usually
    /// takes it to switch the keyboard's language before the editor sees it. The editor's way to open them is
    /// its own, so this hands it an Escape key.
    public func showCompletions() {
        guard let controller, let window = controller.view.window else { return }
        window.makeFirstResponder(controller.textView)
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return }
        NSApp.postEvent(escape, atStart: false)
    }

    public func showFixesAtCursor() {
        guard let controller, let cursor, let offset = controller.cursorPositions.first?.range.location else { return }
        Task {
            await sync(controller.text)
            let found = await fixes(cursor.line, cursor.character)
            let menu = NSMenu()
            if found.isEmpty {
                let none = NSMenuItem(title: String(localized: "No fixes here"), action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            for fix in found { menu.addItem(FixMenuItem(fix)) }
            let textView = controller.textView!
            let rect = textView.layoutManager.rectForOffset(offset) ?? .zero
            menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 2), in: textView)
        }
    }

    /// The fixes at a text offset, as the hover lists them.
    func fixes(at offset: Int) async -> [EditorFix] {
        guard let controller else { return [] }
        let text = controller.text as NSString
        guard offset < text.length else { return [] }
        let (line, character) = Self.lineAndCharacter(of: offset, in: text)
        // Only where there is a problem: elsewhere refactorings would crowd every hover.
        guard problems.contains(where: { problem in
            (problem.start.line, problem.start.character) <= (line, character) && (line, character) <= (problem.end.line, max(problem.end.character, problem.start.character + 1))
        }) else { return [] }
        return await fixes(line, character)
    }

    /// The text at a point of the text view, as a hover shows it: the problems there, then the server's word.
    func hoverText(at offset: Int) async -> String? {
        guard let controller else { return nil }
        let text = controller.text as NSString
        guard offset < text.length else { return nil }
        let (line, character) = Self.lineAndCharacter(of: offset, in: text)
        let here = problems.filter { problem in
            (problem.start.line, problem.start.character) <= (line, character) && (line, character) <= (problem.end.line, max(problem.end.character, problem.start.character + 1))
        }.map(\.message)
        await sync(controller.text)
        let said = await hover(line, character)
        let parts = here + [said].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n—\n\n")
    }

    // MARK: Completion

    public func completionTriggerCharacters() -> Set<String> { triggerCharacters }

    public func completionSuggestionsRequested(textView: TextViewController, cursorPosition: CursorPosition) async -> (windowPosition: CursorPosition, items: [CodeSuggestionEntry])? {
        controller = textView
        let text = textView.text as NSString
        let offset = min(cursorPosition.range.location, text.length)
        let start = Self.wordStart(in: text, before: offset)
        let (line, character) = Self.lineAndCharacter(of: offset, in: text)
        await sync(textView.text)
        offered = await complete(line, character)
        anchor = start
        // Typing goes on while the server answers: filter by what is there now.
        let now = textView.text as NSString
        let cursor = min(textView.cursorPositions.first?.range.location ?? offset, now.length)
        let typed = cursor >= start ? now.substring(with: NSRange(location: start, length: cursor - start)) : ""
        guard typed.allSatisfy(Self.isWord) else { return nil }
        let items = filtered(prefix: typed)
        guard !items.isEmpty else { return nil }
        return (CursorPosition(range: NSRange(location: start, length: 0)), items)
    }

    public func completionOnCursorMove(textView: TextViewController, cursorPosition: CursorPosition) -> [CodeSuggestionEntry]? {
        let text = textView.text as NSString
        let offset = min(cursorPosition.range.location, text.length)
        guard let anchor, offset >= anchor else { return nil }
        let prefix = text.substring(with: NSRange(location: anchor, length: offset - anchor))
        guard prefix.allSatisfy(Self.isWord) else { return nil }
        let items = filtered(prefix: prefix)
        return items.isEmpty ? nil : items
    }

    public func completionWindowDidClose() {
        anchor = nil
    }

    public func completionWindowApplyCompletion(item: CodeSuggestionEntry, textView: TextViewController, cursorPosition: CursorPosition?) {
        guard let item = item as? Suggestion else { return }
        let text = textView.text as NSString
        let offset = min(cursorPosition?.range.location ?? textView.cursorPositions.first?.range.location ?? 0, text.length)
        let start = min(anchor ?? Self.wordStart(in: text, before: offset), offset)
        textView.textView.undoManager?.beginUndoGrouping()
        textView.textView.replaceCharacters(in: NSRange(location: start, length: offset - start), with: item.completion.insert)
        textView.textView.undoManager?.endUndoGrouping()
        anchor = nil
    }

    /// The offered completions that begin with what was typed, case aside; those that only contain it after.
    private func filtered(prefix: String) -> [CodeSuggestionEntry] {
        Self.ranked(offered, typed: prefix).prefix(200).map { Suggestion(completion: $0) }
    }

    /// Servers match loosely ("prl" finds Println): those that begin with what was typed, then contain it, then
    /// have its letters in order — from the first one, then anywhere; case aside, in the server's order within each.
    nonisolated static func ranked(_ items: [EditorCompletion], typed: String) -> [EditorCompletion] {
        let lower = typed.lowercased()
        func rank(_ label: String) -> Int? {
            let label = label.lowercased()
            if lower.isEmpty || label.hasPrefix(lower) { return 0 }
            if label.contains(lower) { return 1 }
            var rest = Substring(lower)
            for character in label where character == rest.first { rest = rest.dropFirst() }
            guard rest.isEmpty else { return nil }
            return label.first == lower.first ? 2 : 3
        }
        return items.enumerated()
            .compactMap { index, item in rank(item.label).map { (rank: $0, index: index, item: item) } }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.item)
    }

    struct Suggestion: CodeSuggestionEntry {
        let completion: EditorCompletion
        var label: String { completion.label }
        var detail: String? { completion.detail }
        var documentation: String? { completion.documentation }
        var pathComponents: [String]? { nil }
        var targetPosition: CursorPosition? { nil }
        var sourcePreview: String? { nil }
        var deprecated: Bool { false }

        var image: Image {
            switch completion.kind {
            case 2, 3, 4: Image(systemName: "f.square")
            case 5, 10: Image(systemName: "p.square")
            case 6, 21: Image(systemName: "v.square")
            case 7, 22, 25: Image(systemName: "c.square")
            case 8: Image(systemName: "i.square")
            case 9: Image(systemName: "m.square")
            case 13, 20: Image(systemName: "e.square")
            case 14: Image(systemName: "k.square")
            default: Image(systemName: "circle.square")
            }
        }

        var imageColor: Color {
            switch completion.kind {
            case 2, 3, 4: .purple
            case 6, 21: .blue
            case 7, 22, 25, 8: .orange
            case 14: .gray
            default: .secondary
            }
        }
    }

    // MARK: Definitions

    public func queryLinks(forRange range: NSRange, textView: TextViewController) async -> [JumpToDefinitionLink]? {
        controller = textView
        let (line, character) = Self.lineAndCharacter(of: range.location, in: textView.text as NSString)
        await sync(textView.text)
        let found = await define(line, character)
        guard !found.isEmpty else { return nil }
        return found.map { location in
            JumpToDefinitionLink(
                url: URL(filePath: location.path), targetRange: CursorPosition(line: location.line + 1, column: location.character + 1),
                typeName: "\((location.path as NSString).lastPathComponent):\(location.line + 1)", sourcePreview: "", documentation: nil
            )
        }
    }

    public func openLink(link: JumpToDefinitionLink) {
        guard let url = link.url else { return }
        open(EditorLocation(path: url.path(percentEncoded: false), line: link.targetRange.start.line - 1, character: link.targetRange.start.column - 1))
    }

    // MARK: Problems

    func showProblems() {
        var lines: [Int: (EditorProblem.Severity, String)] = [:]
        for problem in problems where problem.severity <= .warning {
            let line = problem.start.line + 1
            if let current = lines[line] {
                lines[line] = (min(current.0, problem.severity), current.1 + "\n" + problem.message)
            } else {
                lines[line] = (problem.severity, problem.message)
            }
        }
        marks?.problems = lines
        guard let controller else { return }
        // Drawn by a view of our own over the text: the editor's emphases repaint the text in one colour.
        let textView = controller.textView!
        let layer: ProblemUnderlines
        if let existing = underlines, existing.superview === textView {
            layer = existing
        } else {
            layer = ProblemUnderlines(frame: textView.bounds)
            // Sized by hand as the text changes: constraints from an autoresizing mask would ask the window for
            // another layout pass each time the text view grows, and AppKit stops a window that keeps asking.
            layer.translatesAutoresizingMaskIntoConstraints = false
            textView.addSubview(layer)
            underlines = layer
        }
        let text = controller.text as NSString
        layer.marks = problems.filter { $0.severity <= .warning }.map { problem in
            let start = Self.offset(of: problem.start, in: text)
            var end = Self.offset(of: problem.end, in: text)
            if end <= start { end = min(start + 1, text.length) }
            return (NSRange(location: start, length: max(end - start, 0)), problem.severity == .error ? DebugMarks.errorColor : DebugMarks.warningColor)
        }
        layer.textView = textView
        layer.language = self
        if layer.frame != textView.bounds { layer.frame = textView.bounds }
        layer.needsDisplay = true
    }

    private weak var underlines: ProblemUnderlines?

    // MARK: Text positions

    static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" || character == "$" }

    static func wordStart(in text: NSString, before offset: Int) -> Int {
        var start = offset
        while start > 0, let scalar = UnicodeScalar(text.character(at: start - 1)), isWord(Character(scalar)) { start -= 1 }
        return start
    }

    static func lineAndCharacter(of offset: Int, in text: NSString) -> (Int, Int) {
        var line = 0
        var lineStart = 0
        var index = 0
        while index < offset && index < text.length {
            if text.character(at: index) == 10 {
                line += 1
                lineStart = index + 1
            }
            index += 1
        }
        return (line, offset - lineStart)
    }

    static func offset(of position: (line: Int, character: Int), in text: NSString) -> Int {
        var line = 0
        var index = 0
        while line < position.line && index < text.length {
            if text.character(at: index) == 10 { line += 1 }
            index += 1
        }
        var end = index
        while end < text.length && text.character(at: end) != 10 { end += 1 }
        return min(index + position.character, end)
    }
}

/// Lets the language know its editor, so problems are drawn where the text is.
@MainActor
final class EditorLanguageCoordinator: @preconcurrency TextViewCoordinator {
    let language: EditorLanguage

    init(language: EditorLanguage) {
        self.language = language
    }

    func prepareCoordinator(controller: TextViewController) {
        language.controller = controller
    }

    func controllerDidAppear(controller: TextViewController) {
        language.controller = controller
        language.showProblems()
        #if DEBUG
        // `-StudioDemoType <line>:<text>` types the text, key by key, at the end of a 1-based line, for screenshots.
        if let demo = UserDefaults.standard.string(forKey: "StudioDemoType"), let colon = demo.firstIndex(of: ":"), let line = Int(demo[..<colon]) {
            let typed = String(demo[demo.index(after: colon)...])
            Task { @MainActor [weak controller] in
                try? await Task.sleep(for: .seconds(5))
                guard let controller, let lineRange = controller.textView.layoutManager.textLineForIndex(line - 1)?.range else { return }
                let end = lineRange.location + (controller.text as NSString).substring(with: lineRange).trimmingCharacters(in: .newlines).utf16.count
                controller.view.window?.makeFirstResponder(controller.textView)
                controller.setCursorPositions([CursorPosition(range: NSRange(location: end, length: 0))])
                // "⏎" presses Return, after a pause for the completions; the rest is typed quickly, as people do.
                for character in typed {
                    let keys: [Character: (String, UInt16)] = ["⏎": ("\r", 36), "↓": ("\u{F701}", 125), "↑": ("\u{F700}", 126)]
                    if let (characters, code) = keys[character], let window = controller.view.window {
                        try? await Task.sleep(for: .seconds(2))
                        if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code == 36 ? [] : [.numericPad, .function],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                            NSApp.postEvent(key, atStart: false)
                        }
                    } else {
                        controller.textView.insertText(String(character))
                    }
                    try? await Task.sleep(for: .milliseconds(90))
                }
                FileHandle.standardError.write("StudioDemoType: \((controller.text as NSString).substring(with: controller.textView.layoutManager.textLineForIndex(line - 1)?.range ?? NSRange()))\n".data(using: .utf8)!)
                // `-StudioDemoSnapshot <folder>` draws the app's visible windows there as PNGs once typed.
                guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
                try? await Task.sleep(for: .seconds(3))
                for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                    guard let view = window.contentView?.superview ?? window.contentView,
                          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "window-\(index).png"))
                }
            }
        }
        #endif
    }

    func textViewDidChangeText(controller: TextViewController) {
        language.showProblems()
    }

    func destroy() {}
}

/// Wavy lines under the problems' text, over the editor's text view; clicks go through to the text.
final class ProblemUnderlines: NSView {
    var marks: [(NSRange, NSColor)] = []
    weak var textView: TextView?
    weak var language: EditorLanguage?
    private var rest: Task<Void, Never>?
    private var popover: NSPopover?
    private var shownOffset: Int?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var resizing: (any NSObjectProtocol)?

    /// Keeps to the text view's size, after the layout pass that changed it.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let resizing { NotificationCenter.default.removeObserver(resizing) }
        resizing = nil
        guard let superview else { return }
        superview.postsFrameChangedNotifications = true
        resizing = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: superview, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let bounds = self.superview?.bounds, self.frame != bounds else { return }
                    self.frame = bounds
                }
            }
        }
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        rest?.cancel()
        guard let textView, let layout = textView.layoutManager else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let offset = layout.textOffsetAtPoint(point), let rect = layout.rectForOffset(offset),
              abs(rect.midY - point.y) < rect.height, point.x <= (layout.rectForOffset(max(offset, 1)).map { $0.maxX + 40 } ?? point.x) else {
            close()
            return
        }
        if let shownOffset, abs(shownOffset - offset) <= 2 { return }
        close()
        // Resting the pointer half a second asks; moving on forgets it.
        rest = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil, let self, let language = self.language,
                  let text = await language.hoverText(at: offset), !Task.isCancelled else { return }
            let fixes = await language.fixes(at: offset)
            guard !Task.isCancelled else { return }
            self.show(text, fixes: fixes, at: rect, offset: offset)
        }
    }

    override func mouseExited(with event: NSEvent) {
        rest?.cancel()
        close()
    }

    private func show(_ text: String, fixes: [EditorFix], at rect: NSRect, offset: Int) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.isSelectable = true
        label.preferredMaxLayoutWidth = 520
        let size = label.sizeThatFits(NSSize(width: 520, height: 400))
        // The fixes as buttons under the text, at most five.
        let buttons = fixes.prefix(5).map { fix -> NSButton in
            let button = FixButton(fix) { [weak self] in self?.close() }
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.sizeToFit()
            return button
        }
        let buttonHeight: CGFloat = buttons.isEmpty ? 0 : CGFloat(buttons.count) * 24 + 6
        let width = max(min(size.width, 520), buttons.map(\.frame.width).max() ?? 0)
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: width + 20, height: min(size.height, 400) + 16 + buttonHeight))
        label.frame = NSRect(x: 10, y: 8 + buttonHeight, width: min(size.width, 520), height: min(size.height, 400))
        content.view.addSubview(label)
        for (index, button) in buttons.enumerated() {
            button.frame.origin = NSPoint(x: 8, y: 6 + CGFloat(buttons.count - 1 - index) * 24)
            content.view.addSubview(button)
        }
        let popover = NSPopover()
        popover.contentViewController = content
        popover.behavior = .semitransient
        popover.animates = false
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
        self.popover = popover
        shownOffset = offset
    }

    private func close() {
        popover?.close()
        popover = nil
        shownOffset = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let layout = textView?.layoutManager else { return }
        for (range, color) in marks {
            color.setStroke()
            for rect in layout.rectsFor(range: range) where rect.intersects(dirtyRect.insetBy(dx: 0, dy: -4)) {
                let wave = NSBezierPath()
                wave.lineWidth = 1
                let y = rect.maxY - 1.5
                var x = rect.minX
                wave.move(to: NSPoint(x: x, y: y))
                var up = true
                while x < rect.maxX {
                    x = min(x + 2, rect.maxX)
                    wave.line(to: NSPoint(x: x, y: up ? y - 1.5 : y))
                    up.toggle()
                }
                wave.stroke()
            }
        }
    }
}

/// A fix as a button in the hover; it closes the hover as it applies.
final class FixButton: NSButton {
    private let fix: EditorFix
    private let done: () -> Void

    init(_ fix: EditorFix, done: @escaping () -> Void) {
        self.fix = fix
        self.done = done
        super.init(frame: .zero)
        title = "💡 " + fix.title
        bezelStyle = .inline
        target = self
        action = #selector(run)
    }

    required init?(coder: NSCoder) { fatalError("Not made from a nib") }

    @objc private func run() {
        let fix = fix
        done()
        Task { @MainActor in await fix.apply() }
    }
}

/// A fix as a menu item, for ⌥⏎.
final class FixMenuItem: NSMenuItem {
    private let fix: EditorFix

    init(_ fix: EditorFix) {
        self.fix = fix
        super.init(title: fix.title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("Not made from a nib") }

    @objc private func run() {
        let fix = fix
        Task { @MainActor in await fix.apply() }
    }
}
