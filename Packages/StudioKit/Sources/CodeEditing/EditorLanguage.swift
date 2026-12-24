import AppKit
import CodeEditSourceEditor
import CodeEditTextView
import SwiftUI

/// A completion a language server offers, as the editor shows and inserts it.
public struct EditorCompletion: Sendable, Equatable {
    enum Origin { case server, user, document, project }
    var origin = Origin.server
    public let label: String
    public let detail: String?
    public let documentation: String?
    public let insert: String
    /// LSP's CompletionItemKind.
    public let kind: Int
    /// The text it replaces, when the server says: 0-based lines and UTF-16 columns.
    public var replaces: EditorRange?
    /// Edits elsewhere that come with it: the import of what it names.
    public var extraEdits: [EditorEdit] = []
    /// What typing is matched against, where it isn't the label.
    public var filterText: String?
    /// `insert` is an LSP snippet, with places to fill in.
    public var isSnippet = false
    public var preselect = false
    public var deprecated = false
    /// The signature or module beside the label.
    public var labelDetail: String?
    /// Characters that, typed while it is picked in the list, put it in and then themselves: `.` after a name.
    public var commitCharacters: Set<String> = []
    /// Asks the server for what it left out — the import, the documentation — once the item is chosen.
    public var resolve: (@Sendable () async -> EditorCompletion?)?

    public init(label: String, detail: String?, documentation: String?, insert: String, kind: Int) {
        self.label = label
        self.detail = detail
        self.documentation = documentation
        self.insert = insert
        self.kind = kind
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.origin == rhs.origin && lhs.label == rhs.label && lhs.detail == rhs.detail && lhs.documentation == rhs.documentation && lhs.insert == rhs.insert && lhs.kind == rhs.kind
            && lhs.replaces == rhs.replaces && lhs.extraEdits == rhs.extraEdits && lhs.filterText == rhs.filterText && lhs.isSnippet == rhs.isSnippet
    }
}

/// A span of text by 0-based lines and UTF-16 columns, as language servers count.
public struct EditorRange: Sendable, Equatable {
    public let startLine: Int, startCharacter: Int, endLine: Int, endCharacter: Int

    public init(startLine: Int, startCharacter: Int, endLine: Int, endCharacter: Int) {
        self.startLine = startLine
        self.startCharacter = startCharacter
        self.endLine = endLine
        self.endCharacter = endCharacter
    }
}

public struct EditorEdit: Sendable, Equatable {
    public let range: EditorRange
    public let text: String

    public init(range: EditorRange, text: String) {
        self.range = range
        self.text = text
    }
}

/// The parameters of the call being typed, as the server knows them.
public struct EditorSignature: Sendable, Equatable {
    public let label: String
    public let documentation: String?
    /// The parameter the cursor is at, as a UTF-16 range of the label.
    public let active: Range<Int>?
    /// "1 of 3" where the call has several signatures.
    public let overloads: String?

    public init(label: String, documentation: String?, active: Range<Int>?, overloads: String?) {
        self.label = label
        self.documentation = documentation
        self.active = active
        self.overloads = overloads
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

    public static func contains(start: (Int, Int), end: (Int, Int), point: (Int, Int)) -> Bool {
        start == end ? point == start : start <= point && point < end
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
    /// Completions at a 0-based line and UTF-16 column, started by the character typed if the server named it; and
    /// whether the list is incomplete, to be asked again as typing goes on.
    public var complete: (Int, Int, String?) async -> (items: [EditorCompletion], isIncomplete: Bool) = { _, _, _ in ([], false) } {
        didSet { hasServer = true }
    }
    fileprivate var hasServer = false
    /// The parameters of the call at a 0-based line and column, asked after one of `signatureTriggers` or as the
    /// cursor moves inside the call.
    public var signature: (Int, Int, String?) async -> EditorSignature? = { _, _, _ in nil }
    public var signatureTriggers: Set<String> = []
    /// The file's name, for the AI suggestions' question.
    public var fileName = ""
    public var snippetVariables: [String: String] = [:]
    public var userSnippets: () -> [UserSnippet] = { [] }
    public var projectNames: (ProjectCompletion) async -> [String] = { _ in [] }
    public var suggestDocumentWords = true

    public var selectedText: String {
        guard let controller, let selection = controller.cursorPositions.first?.range,
              selection.length > 0, NSMaxRange(selection) <= (controller.text as NSString).length else { return "" }
        return (controller.text as NSString).substring(with: selection)
    }

    public var selectedRange: EditorRange? {
        guard let controller, let selection = controller.cursorPositions.first?.range else { return nil }
        let text = controller.text as NSString
        let start = Self.lineAndCharacter(of: selection.location, in: text)
        let end = Self.lineAndCharacter(of: selection.upperBound, in: text)
        return EditorRange(startLine: start.0, startCharacter: start.1, endLine: end.0, endCharacter: end.1)
    }
    /// AI suggestions as you type: set by AI Studio, nil in the editor alone. Asked with the file around the cursor,
    /// answers what to put in there.
    nonisolated(unsafe) public static var suggestInline: (@Sendable (InlineRequest) async -> String?)?
    /// The user default that turns them on.
    public static let inlineKey = "InlineAISuggestions"
    let ghost = InlineGhost()
    /// The completion list is open.
    var isListOpen: Bool { anchor != nil }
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
    private var anchor: Int?
    private var completionTask: Task<Void, Never>?
    private var revision = 0
    private var showingRevision = 0
    private var showingCursor = 0
    private var lastServerItems: [EditorCompletion] = []
    private var lastPrefix = ""
    private var insertedRevision: Int?
    private lazy var panel: CompletionPanel = {
        let view = CompletionPanel()
        view.highlight = { [weak self] in self?.picked = $0 }
        view.dismiss = { [weak self] in self?.completionWindowDidClose() }
        view.choose = { [weak self] entry in
            guard let self, let controller = self.controller else { return }
            if self.choosingField, self.isInSnippet, self.showingRevision == self.revision,
               controller.cursorPositions.first?.range == self.snippetStops[self.snippetIndex].first {
                self.completionWindowDidClose()
                controller.textView.insertText(entry.insert)
                return
            }
            guard self.showingRevision == self.revision,
                  controller.cursorPositions.first?.range == NSRange(location: self.showingCursor, length: 0) else {
                self.completionWindowDidClose()
                return
            }
            let position = self.anchor
            self.completionWindowDidClose()
            self.anchor = position
            self.completionWindowApplyCompletion(item: Suggestion(completion: entry), textView: controller, cursorPosition: nil)
        }
        return view
    }()

    /// The item picked in the list now: the first until the arrows move.
    private var picked: EditorCompletion?
    /// A snippet put in: its places still to visit with Tab, as offsets of the text, and the one the cursor is in.
    private var snippetStops: [[NSRange]] = []
    private var transforms: [SnippetTransform] = []
    private var choices: [Int: [String]] = [:]
    private var choosingField = false
    private var snippetIndex = 0
    private var snippetLength = 0
    private var keyMonitor: Any?
    fileprivate var shortcutMonitor: Any?

    fileprivate func installShortcuts() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.characters == ">", flags.subtracting(.shift).isEmpty {
                let number = event.windowNumber
                if MainActor.assumeIsolated({ self?.closeTag(in: number) == true }) { return nil }
            }
            guard flags == [.control, .option], let key = Int(event.charactersIgnoringModifiers ?? "") else { return event }
            let number = event.windowNumber
            let handled = MainActor.assumeIsolated {
                guard let self, let controller = self.controller, let window = controller.view.window,
                      window.windowNumber == number, window.firstResponder === controller.textView,
                      let item = self.userSnippets().first(where: { $0.hotkey == key && $0.matches(fileName: self.fileName) }) else { return false }
                self.insertSnippet(item)
                return true
            }
            return handled ? nil : event
        }
    }


    private func closeTag(in number: Int) -> Bool {
        guard let controller, let window = controller.view.window, window.windowNumber == number,
              window.firstResponder === controller.textView, controller.textView.isEditable,
              controller.cursorPositions.count == 1, let cursor = controller.cursorPositions.first?.range, cursor.length == 0 else { return false }
        let text = controller.text as NSString
        let n = cursor.location
        guard n <= text.length else { return false }
        let before = text.substring(with: NSRange(location: max(0, n - 1024), length: min(n, 1024)))
        let after = text.substring(with: NSRange(location: n, length: min(256, text.length - n)))
        guard let closing = ProjectCompletion.closingTag(before: before, after: after, extension: fileType) else { return false }
        completionWindowDidClose()
        controller.textView.replaceCharacters(in: cursor, with: ">" + closing)
        controller.setCursorPositions([CursorPosition(range: NSRange(location: n + 1, length: 0))])
        return true
    }

    public init() {
        SuggestionHighlight.install()
        ghost.language = self
    }

    /// The cursor's 0-based line and UTF-16 column, for renaming the symbol there.
    public var cursor: (line: Int, character: Int)? {
        guard let controller, let offset = controller.cursorPositions.first?.range.location else { return nil }
        return Self.lineAndCharacter(of: offset, in: controller.text as NSString)
    }

    /// Open completions directly for the toolbar and Option-Space.
    public func showCompletions() {
        guard let controller, let window = controller.view.window else { return }
        window.makeFirstResponder(controller.textView)
        insertedRevision = nil
        requestList()
    }

    public func showFixesAtCursor() {
        guard let controller, let cursor, let offset = controller.cursorPositions.first?.range.location else { return }
        showFixes(line: cursor.line, character: cursor.character, offset: offset)
    }

    private func showFixes(line: Int, character: Int, offset: Int) {
        guard let controller else { return }
        let version = revision
        Task {
            await sync(controller.text)
            let found = await fixes(line, character)
            guard version == revision, controller.view.window != nil else { return }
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
            EditorProblem.contains(start: problem.start, end: problem.end, point: (line, character))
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
            EditorProblem.contains(start: problem.start, end: problem.end, point: (line, character))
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
        if insertedRevision == revision { insertedRevision = nil; return nil }
        requestList()
        // The built-in window can only consume a single result.
        return nil
    }

    public func completionOnCursorMove(textView: TextViewController, cursorPosition: CursorPosition) -> [CodeSuggestionEntry]? {
        nil
    }

    fileprivate func requestList() {
        completionTask?.cancel()
        completionTask = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, let view = self.controller,
                  let window = view.view.window, window.firstResponder === view.textView,
                  view.cursorPositions.count == 1, let range = view.cursorPositions.first?.range, range.length == 0 else { return }
            let text = view.text as NSString
            let offset = min(range.location, text.length)
            let head = text.substring(with: NSRange(location: max(0, offset - 512), length: min(offset, 512)))
            let line = String(head.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
            let context = ProjectCompletion.context(line, extension: self.fileType)
            let start = context.map { offset - $0.prefix.utf16.count } ?? Self.wordStart(in: text, before: offset)
            let typed = text.substring(with: NSRange(location: start, length: offset - start))
            guard typed.first?.isNumber != true, let rect = view.textView.layoutManager.rectForOffset(start) else {
                self.completionWindowDidClose()
                return
            }
            let before = start > 0 ? text.substring(with: NSRange(location: start - 1, length: 1)) : ""
            let trigger = typed.isEmpty && self.triggerCharacters.contains(before) ? before : nil
            let version = self.revision
            let delay = CompletionPreferences.value(CompletionPreferences.delay, default: 60, in: 0...500)
            let updating = self.anchor == start
            if !updating, delay > 0 {
                guard (try? await Task.sleep(for: .milliseconds(delay))) != nil else { return }
            }
            guard !Task.isCancelled, self.revision == version, view.cursorPositions.first?.range == range, window.firstResponder === view.textView else { return }
            var local: [EditorCompletion] = []
            if context == nil, before != ".", trigger == nil {
                local = self.userSnippets().filter { $0.matches(fileName: self.fileName) }.map { $0.completion() }
                if typed.count >= 2, self.suggestDocumentWords, UserDefaults.standard.object(forKey: CompletionPreferences.words) as? Bool != false {
                    local += LocalCompletions.words(in: text, start: start, end: offset, excluding: Set(local.map(\.label)))
                }
            }
            @MainActor func display(_ entries: [EditorCompletion]) {
                let limit = CompletionPreferences.value(CompletionPreferences.limit, default: 100, in: 5...200)
                let labels = Set(entries.map(\.label))
                let all = entries + local.filter { $0.origin != .document || !labels.contains($0.label) }
                let items = Self.ranked(all, typed: typed, recent: Self.recentByType[self.fileType] ?? [])
                guard !items.isEmpty else {
                    if self.anchor != nil { self.panel.close() }
                    self.anchor = nil
                    self.picked = nil
                    return
                }
                self.ghost.stop()
                self.anchor = start
                self.fixButton?.isHidden = true
                self.showingRevision = version
                self.showingCursor = offset
                self.panel.present(Array(items.prefix(limit)), prefix: typed, at: window.convertToScreen(view.textView.convert(rect, to: nil)), parent: window)
            }
            if let context {
                let names = await self.projectNames(context.source)
                guard !Task.isCancelled, self.revision == version, view.cursorPositions.first?.range == range, window.firstResponder === view.textView else { return }
                local = context.source.items(names, prefix: typed)
            }
            display(updating && typed.hasPrefix(self.lastPrefix) ? self.lastServerItems : [])
            guard self.hasServer else { return }
            if updating, delay > 0 {
                guard (try? await Task.sleep(for: .milliseconds(delay))) != nil else { return }
            }
            guard let row = view.textView.layoutManager.textLineForOffset(offset) else { return }
            let character = offset - row.range.location
            await self.sync(view.text)
            guard !Task.isCancelled else { return }
            let answer = await self.complete(row.index, character, trigger)
            guard !Task.isCancelled, self.revision == version, view.cursorPositions.first?.range == range, window.firstResponder === view.textView else { return }
            self.lastPrefix = typed
            self.lastServerItems = answer.items
            display(answer.items)
        }
    }

    fileprivate func didEdit() {
        revision &+= 1
        if choosingField { completionWindowDidClose() }
        if let undo = controller?.textView.undoManager, undo.isUndoing || undo.isRedoing {
            endSnippet()
            completionWindowDidClose()
            insertedRevision = revision
            return
        }
        guard let view = controller, let offset = view.cursorPositions.first?.range.location else { return }
        guard let anchor else {
            let text = view.text as NSString
            if offset > 0, offset <= text.length, [47, 45, 36].contains(text.character(at: offset - 1)) { requestList() }
            return
        }
        let text = view.text as NSString
        guard offset >= anchor, offset <= text.length else { completionWindowDidClose(); return }
        let prefix = text.substring(with: NSRange(location: anchor, length: offset - anchor))
        if prefix.last == "/" || prefix.last == "-" || prefix.last == "\"" || prefix.last == "'" {
            requestList()
        } else if !prefix.allSatisfy(Self.isWord) {
            commitIfTyped(prefix, at: offset, in: view)
            completionWindowDidClose()
        } else if prefix.isEmpty {
            completionWindowDidClose()
        } else { requestList() }
    }

    public func completionWindowDidClose() {
        completionTask?.cancel()
        completionTask = nil
        choosingField = false
        lastServerItems = []
        let wasOpen = anchor != nil
        if wasOpen { panel.close() }
        anchor = nil
        picked = nil
        if wasOpen { placeFixButton() }
    }

    nonisolated static func wordEnd(in text: NSString, from offset: Int) -> Int {
        var end = offset
        while end < text.length, let scalar = UnicodeScalar(text.character(at: end)), isWord(Character(scalar)) { end += 1 }
        return end
    }

    public func completionWindowApplyCompletion(item: CodeSuggestionEntry, textView: TextViewController, cursorPosition: CursorPosition?) {
        guard let item = item as? Suggestion else { return }
        let completion = item.completion
        let text = textView.text as NSString
        let offset = min(cursorPosition?.range.location ?? textView.cursorPositions.first?.range.location ?? 0, text.length)
        // Where the server says, up to the cursor however far typing went on; else the word before the cursor.
        var start = min(anchor ?? Self.wordStart(in: text, before: offset), offset)
        var end = start < offset ? Self.wordEnd(in: text, from: offset) : offset
        if isInSnippet { end = min(end, max(offset, snippetStops[snippetIndex][0].upperBound)) }
        if let range = completion.replaces {
            start = min(Self.offset(of: (range.startLine, range.startCharacter), in: text), offset)
            end = max(Self.offset(of: (range.endLine, range.endCharacter), in: text), offset)
        }
        insert(completion, in: textView, start: start, end: end)
    }

    /// The snippets menu replaces only the selection, never an adjacent identifier.
    public func insertSnippet(_ snippet: UserSnippet) {
        guard let controller, let window = controller.view.window,
              let range = controller.cursorPositions.first?.range, NSMaxRange(range) <= (controller.text as NSString).length else { return }
        window.makeFirstResponder(controller.textView)
        insert(snippet.completion(), in: controller, start: range.location, end: NSMaxRange(range))
    }

    private func insert(_ completion: EditorCompletion, in textView: TextViewController, start: Int, end: Int) {
        let text = textView.text as NSString
        let places: (text: String, groups: [[NSRange]], transforms: [SnippetTransform], choices: [Int: [String]])
        if completion.origin == .user {
            let line = text.lineRange(for: NSRange(location: start, length: 0))
            let leading = text.substring(with: NSRange(location: line.location, length: start - line.location))
            let indent = String(leading.prefix { $0 == " " || $0 == "\t" })
            var variables = snippetVariables
            let row = textView.textView.layoutManager.textLineForOffset(start)?.index ?? 0
            variables["TM_LINE_INDEX"] = String(row)
            variables["TM_LINE_NUMBER"] = String(row + 1)
            variables["TM_CURRENT_LINE"] = text.substring(with: line).trimmingCharacters(in: .newlines)
            let left = Self.wordStart(in: text, before: start)
            variables["TM_CURRENT_WORD"] = text.substring(with: NSRange(location: left, length: Self.wordEnd(in: text, from: start) - left))
            places = UserSnippet(body: completion.insert).linked(indent: indent, file: fileName, selection: selectedText, context: variables)
        } else if completion.isSnippet {
            places = Snippet.linked(completion.insert)
        } else {
            places = (completion.insert, [[NSRange(location: (completion.insert as NSString).length, length: 0)]], [], [:])
        }
        completionWindowDidClose()
        let insert = places.text
        remember(completion)
        let textView = textView
        textView.textView.undoManager?.beginUndoGrouping()
        // The import and the like first, from the bottom up, then the item itself where they moved it.
        let shift = apply(completion.extraEdits, in: textView, before: start)
        textView.textView.replaceCharacters(in: NSRange(location: start + shift, length: end - start), with: insert)
        textView.textView.undoManager?.endUndoGrouping()
        let groups = places.groups.map { group in
            group.map { NSRange(location: $0.location + start + shift, length: $0.length) }
        }
        let keepOuter = isInSnippet && groups.count == 1 && completion.extraEdits.isEmpty
        if !keepOuter { endSnippet() }
        textView.setCursorPositions(groups[0].map { CursorPosition(range: $0) })
        completionTask?.cancel()
        insertedRevision = revision
        Task { [weak self] in
            await Task.yield()
            self?.insertedRevision = nil
        }
        // Places to fill in after the first: Tab goes on to them.
        if groups.count > 1 {
            choices = places.choices
            transforms = places.transforms
            for i in transforms.indices { transforms[i].range.location += start + shift }
            startSnippet(groups, in: textView)
            showChoices()
        }
        // Servers that leave the import out of the list give it when the item is chosen.
        guard completion.extraEdits.isEmpty, let resolve = completion.resolve else { return }
        let version = revision
        let placed = start + shift
        Task { [weak self, weak textView] in
            guard let resolved = await resolve(), !resolved.extraEdits.isEmpty, let self, let textView, self.revision == version, self.controller === textView else { return }
            // Only edits above the item: the text below it has changed since the list was asked.
            let above = resolved.extraEdits.filter { Self.offset(of: ($0.range.endLine, $0.range.endCharacter), in: textView.text as NSString) <= placed }
            guard !above.isEmpty else { return }
            let cursors = textView.cursorPositions.map(\.range)
            guard !cursors.isEmpty, cursors.allSatisfy({ $0.location >= placed }) else { return }
            textView.textView.undoManager?.beginUndoGrouping()
            let moved = self.apply(above, in: textView, before: placed)
            textView.textView.undoManager?.endUndoGrouping()
            func shifted(_ range: NSRange) -> NSRange {
                NSRange(location: range.location + moved, length: range.length)
            }
            if self.isInSnippet {
                self.snippetStops = self.snippetStops.map { $0.map(shifted) }
                for i in self.transforms.indices { self.transforms[i].range.location += moved }
                self.snippetLength = (textView.text as NSString).length
            }
            textView.setCursorPositions(cursors.map { CursorPosition(range: shifted($0)) })
        }
    }

    /// The character just typed after a name, when the item picked takes it — `.` after a variable in TypeScript —
    /// puts the item in first and the character after it, as VS Code does.
    private func commitIfTyped(_ prefix: String, at offset: Int, in textView: TextViewController) {
        guard let typed = prefix.last, let picked, picked.commitCharacters.contains(String(typed)) else { return }
        let word = prefix.dropLast()
        guard !word.isEmpty, word.allSatisfy(Self.isWord), picked.label != String(word) || picked.insert != String(word) else { return }
        let version = revision
        let item = Suggestion(completion: picked)
        // After the editor has finished with the key.
        DispatchQueue.main.async { [weak self, weak textView] in
            MainActor.assumeIsolated {
                guard let self, let textView, self.revision == version else { return }
                let now = textView.text as NSString
                guard offset <= now.length, offset > 0, now.substring(with: NSRange(location: offset - 1, length: 1)) == String(typed) else { return }
                textView.textView.replaceCharacters(in: NSRange(location: offset - 1, length: 1), with: "")
                self.anchor = offset - 1 - (word as NSString).length
                self.completionWindowApplyCompletion(item: item, textView: textView, cursorPosition: CursorPosition(range: NSRange(location: offset - 1, length: 0)))
                self.endSnippet()
                guard let cursor = textView.cursorPositions.first?.range else { return }
                textView.textView.replaceCharacters(in: NSRange(location: cursor.location, length: cursor.length), with: String(typed))
                textView.setCursorPositions([CursorPosition(range: NSRange(location: cursor.location + 1, length: 0))])
            }
        }
    }

    // MARK: Snippet places

    private func startSnippet(_ stops: [[NSRange]], in textView: TextViewController) {
        ghost.stop()
        snippetStops = stops
        snippetIndex = 0
        snippetLength = (textView.text as NSString).length
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let (code, shift, window) = (event.keyCode, event.modifierFlags.contains(.shift), event.windowNumber)
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let controller = self.controller, !self.snippetStops.isEmpty,
                      controller.textView.window?.firstResponder === controller.textView, controller.textView.window?.windowNumber == window,
                      // The list open takes its keys.
                      self.anchor == nil else { return false }
                switch code {
                case 48:
                    self.moveInSnippet(shift ? -1 : 1)
                    return true
                case 53:
                    if let first = controller.cursorPositions.first { controller.setCursorPositions([first]) }
                    self.endSnippet()
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    /// Text typed in the place the cursor is in moves the places after it.
    func snippetTextChanged() {
        guard !snippetStops.isEmpty, let controller else { return }
        // A multi-cursor edit may deliver one notification for each occurrence.
        // Measure the total change once all cursors have been updated.
        let version = revision
        Task { [weak self, weak controller] in
            guard let self, let controller, self.revision == version, self.isInSnippet else { return }
            self.updateStops(controller)
        }
    }

    private func updateStops(_ controller: TextViewController) {
        let length = (controller.text as NSString).length
        let delta = length - snippetLength
        snippetLength = length
        let active = snippetStops[snippetIndex]
        guard delta % active.count == 0, controller.cursorPositions.count == active.count else { endSnippet(); return }
        let change = delta / active.count
        for i in snippetStops.indices {
            for j in snippetStops[i].indices {
                let old = snippetStops[i][j]
                let before = active.filter { $0.location < old.location || ($0.location == old.location && i > snippetIndex) }
                let location = old.location + change * before.count
                let size = old.length + (i == snippetIndex ? change : 0)
                guard location >= 0, size >= 0, location + size <= length else { endSnippet(); return }
                snippetStops[i][j] = NSRange(location: location, length: size)
            }
        }
        for i in transforms.indices {
            let start = transforms[i].range.location
            transforms[i].range.location += change * active.filter { $0.upperBound <= start }.count
            guard transforms[i].range.location >= 0, transforms[i].range.upperBound <= length else { endSnippet(); return }
        }
        let fields = snippetStops[snippetIndex]
        guard let cursor = controller.cursorPositions.first?.range, cursor.location >= fields[0].location,
              cursor.upperBound <= fields[0].upperBound else { endSnippet(); return }
        // After replacing several selections CodeEdit keeps secondary cursors at their old offsets.
        if fields.count > 1 {
            let relative = cursor.location - fields[0].location
            controller.setCursorPositions(fields.map {
                CursorPosition(range: NSRange(location: $0.location + relative, length: cursor.length))
            })
        }
    }

    private func showChoices() {
        guard let options = choices[snippetIndex], !options.isEmpty, let controller,
              let window = controller.view.window, let range = snippetStops[snippetIndex].first,
              let rect = controller.textView.layoutManager.rectForOffset(range.location) else { return }
        choosingField = true
        anchor = range.location
        showingRevision = revision
        showingCursor = range.location
        let entries = options.map { EditorCompletion(label: $0, detail: nil, documentation: nil, insert: $0, kind: 12) }
        panel.present(entries, prefix: "", at: window.convertToScreen(controller.textView.convert(rect, to: nil)), parent: window)
    }

    private func moveInSnippet(_ step: Int) {
        guard let controller else { return }
        let next = snippetIndex + step
        guard snippetStops.indices.contains(next) else {
            if step > 0 { endSnippet() }
            return
        }
        applyTransforms(in: controller)
        snippetIndex = next
        controller.setCursorPositions(snippetStops[next].map { CursorPosition(range: $0) })
        // The last place is where the cursor ends: the snippet is done.
        if next == snippetStops.count - 1 { endSnippet() } else { showChoices() }
    }

    /// Transformed mirrors update when leaving the field, as in VS Code.
    private func applyTransforms(in view: TextViewController) {
        let changes = transforms.indices.filter { transforms[$0].field == snippetIndex }
        guard !changes.isEmpty else { return }
        let text = view.text as NSString
        let source = snippetStops[snippetIndex][0]
        guard source.upperBound <= text.length else { return }
        let value = text.substring(with: source)
        view.textView.undoManager?.beginUndoGrouping()
        defer { view.textView.undoManager?.endUndoGrouping() }
        for index in changes.reversed() {
            let old = transforms[index].range
            guard old.upperBound <= (view.text as NSString).length else { continue }
            let replacement = transforms[index].apply(value)
            let delta = replacement.utf16.count - old.length
            view.textView.replaceCharacters(in: old, with: replacement)
            transforms[index].range.length += delta
            for i in transforms.indices where i != index && transforms[i].range.location >= old.upperBound {
                transforms[i].range.location += delta
            }
            for i in snippetStops.indices {
                for j in snippetStops[i].indices where snippetStops[i][j].location >= old.upperBound && i != snippetIndex {
                    snippetStops[i][j].location += delta
                }
            }
        }
        snippetLength = (view.text as NSString).length
        insertedRevision = revision
    }

    var isInSnippet: Bool { !snippetStops.isEmpty }

    func endSnippet() {
        snippetStops = []
        transforms = []
        choices = [:]
        if choosingField { completionWindowDidClose() }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Makes edits, bottom up; gives how far the text at `before` moved.
    private func apply(_ edits: [EditorEdit], in textView: TextViewController, before: Int) -> Int {
        var shift = 0
        let text = textView.text as NSString
        let placed = edits.map { edit -> (NSRange, String) in
            let start = Self.offset(of: (edit.range.startLine, edit.range.startCharacter), in: text)
            let end = max(Self.offset(of: (edit.range.endLine, edit.range.endCharacter), in: text), start)
            return (NSRange(location: start, length: end - start), edit.text)
        }.sorted { $0.0.location > $1.0.location }
        for (range, replacement) in placed {
            textView.textView.replaceCharacters(in: range, with: replacement)
            if range.location <= before { shift += (replacement as NSString).length - range.length }
        }
        return shift
    }

    public func completionWindowDidSelect(item: CodeSuggestionEntry) {
        if let item = item as? Suggestion { picked = item.completion }
    }

    /// Items chosen lately, newest last: what was picked once comes first again, as in VS Code.
    private static var recentByType: [String: [String]] = [:]
    private var fileType: String { (fileName as NSString).pathExtension.lowercased() }

    private func remember(_ completion: EditorCompletion) {
        var recent = Self.recentByType[fileType] ?? []
        recent.removeAll { $0 == completion.label }
        recent.append(completion.label)
        Self.recentByType[fileType] = Array(recent.suffix(200))
    }

    /// Servers match loosely ("prl" finds Println): those that begin with what was typed, then whose word starts
    /// spell it (`gBN` → getByName), then contain it, then have its letters in order; case aside. Within each, the
    /// item the server preselects and those chosen lately first, then the server's order.
    nonisolated static func ranked(_ items: [EditorCompletion], typed: String, recent: [String] = []) -> [EditorCompletion] {
        let lower = typed.lowercased()
        func rank(_ item: EditorCompletion) -> Int? {
            let name = item.filterText ?? item.label
            let label = name.lowercased()
            if item.origin == .user {
                guard label.hasPrefix(lower) else { return nil }
                if lower.isEmpty { return 0 }
                return name == typed ? -4 : (label == lower ? -2 : 0)
            }
            if item.origin == .document {
                guard lower.count >= 2, label.hasPrefix(lower), label != lower else { return nil }
                return 1
            }
            if lower.isEmpty { return 0 }
            if name == typed { return -3 }
            if label == lower { return -2 }
            if name.hasPrefix(typed) { return -1 }
            if label.hasPrefix(lower) { return 0 }
            if lower.count == 1 { return nil }
            if humps(name).hasPrefix(lower) { return 1 }
            if label.contains(lower) { return 2 }
            var rest = Substring(lower)
            for character in label where character == rest.first { rest = rest.dropFirst() }
            guard rest.isEmpty else { return nil }
            return label.first == lower.first ? 3 : 4
        }
        let recency = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: max)
        var matches: [(rank: Int, penalty: Int, boost: Int, index: Int, item: EditorCompletion)] = []
        for (index, item) in items.enumerated() {
            guard let score = rank(item) else { continue }
            let boost = item.preselect ? -1_000_000 : -(recency[item.label] ?? -1)
            matches.append((score, item.deprecated ? 1 : 0, boost, index, item))
        }
        matches.sort {
            ($0.rank, $0.penalty, $0.boost, $0.index) < ($1.rank, $1.penalty, $1.boost, $1.index)
        }
        // Keep overloads and distinct auto-imports, even if the labels coincide.
        var seen: [String: [EditorCompletion]] = [:]
        return matches.compactMap { match in
            let item = match.item
            guard !seen[item.label, default: []].contains(where: {
                $0.labelDetail == item.labelDetail && $0 == item && $0.commitCharacters == item.commitCharacters
            }) else { return nil }
            seen[item.label, default: []].append(item)
            return item
        }
    }

    /// The first letters of a name's words, lowercased: getByName → gbn, URL_PATH → up.
    nonisolated static func humps(_ name: String) -> String {
        var result = ""
        var previous: Character?
        for character in name {
            let starts = previous == nil || previous == "_" || previous == "-" || previous == "$"
                || (character.isUppercase && previous.map { $0.isLowercase || $0.isNumber } == true)
            if starts, character.isLetter || character.isNumber { result.append(Character(character.lowercased())) }
            previous = character
        }
        return result
    }

    struct Suggestion: CodeSuggestionEntry {
        let completion: EditorCompletion
        var label: String { completion.label }
        var detail: String? {
            switch completion.origin {
            case .document: String(localized: "Current file")
            case .user: completion.detail ?? String(localized: "Snippet")
            case .server, .project: completion.labelDetail ?? completion.detail
            }
        }
        /// The prose of its documentation; its first code block shows above it, highlighted.
        var documentation: String? { completion.documentation.flatMap { CompletionDocs.split($0).text } }
        var pathComponents: [String]? { nil }
        var targetPosition: CursorPosition? { nil }
        var sourcePreview: String? {
            if completion.origin == .user { return UserSnippet(body: completion.insert).expansion().text }
            return completion.documentation.flatMap { CompletionDocs.split($0).code }
        }
        var deprecated: Bool { completion.deprecated }

        var image: Image {
            switch completion.kind {
            case 2, 3, 4: Image(systemName: "f.square")
            case 5, 10: Image(systemName: "p.square")
            case 6: Image(systemName: "v.square")
            case 21: Image(systemName: "c.square.fill")
            case 7, 25: Image(systemName: "c.square")
            case 22: Image(systemName: "s.square")
            case 8: Image(systemName: "i.square")
            case 9: Image(systemName: "m.square")
            case 13, 20: Image(systemName: "e.square")
            case 14: Image(systemName: "k.square")
            case 15: Image(systemName: "curlybraces.square")
            case 17, 19: Image(systemName: "doc")
            case 12: Image(systemName: "number.square")
            case 23: Image(systemName: "bolt.square")
            case 24: Image(systemName: "plus.forwardslash.minus")
            default: Image(systemName: "circle.square")
            }
        }

        var imageColor: Color {
            switch completion.kind {
            case 2, 3, 4: .purple
            case 6, 21, 12: .blue
            case 7, 22, 25, 8: .orange
            case 13, 20: .teal
            case 15: .green
            case 14: .gray
            default: .secondary
            }
        }
    }

    // MARK: Parameters of the call

    private var signatureTask: Task<Void, Never>?
    private var signaturePopover: NSPopover?
    private var signatureLabel: NSTextField?

    /// After `(` or `,` — the server's characters — the call's parameters show over the cursor, the one being typed
    /// in bold; they follow while it stays inside the call, and go at `)` or once the server has none.
    func textChanged() {
        guard let controller, !signatureTriggers.isEmpty else { return }
        let text = controller.text as NSString
        guard let offset = controller.cursorPositions.first?.range.location, offset <= text.length else { return }
        let before = offset > 0 ? text.substring(with: NSRange(location: offset - 1, length: 1)) : ""
        if before == ")" || before == "\n" {
            closeSignature()
            return
        }
        let trigger = signatureTriggers.contains(before) ? before : nil
        guard trigger != nil || signaturePopover != nil else { return }
        signatureTask?.cancel()
        signatureTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(80))) != nil, let self, let controller = self.controller else { return }
            guard let row = controller.textView.layoutManager.textLineForOffset(offset) else { return }
            await self.sync(controller.text)
            let found = await self.signature(row.index, offset - row.range.location, trigger)
            guard !Task.isCancelled else { return }
            if let found { self.showSignature(found, at: offset) } else { self.closeSignature() }
        }
    }

    func closeSignature() {
        signatureTask?.cancel()
        signaturePopover?.close()
        signaturePopover = nil
        signatureLabel = nil
    }

    private func showSignature(_ signature: EditorSignature, at offset: Int) {
        guard let textView = controller?.textView, textView.window != nil, let rect = textView.layoutManager.rectForOffset(offset) else { return }
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let shown = NSMutableAttributedString(string: signature.label, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        if let active = signature.active, active.upperBound <= (signature.label as NSString).length {
            shown.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold),
                                 .foregroundColor: NSColor.controlAccentColor], range: NSRange(location: active.lowerBound, length: active.count))
        }
        if let overloads = signature.overloads {
            shown.append(NSAttributedString(string: "   " + overloads, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        if let documentation = signature.documentation?.trimmingCharacters(in: .whitespacesAndNewlines), !documentation.isEmpty {
            let lines = documentation.split(separator: "\n", omittingEmptySubsequences: false).prefix(4).joined(separator: "\n")
            shown.append(NSAttributedString(string: "\n" + lines, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        // The open one changes its text in place, without a flicker.
        if let popover = signaturePopover, let label = signatureLabel, popover.isShown {
            label.attributedStringValue = shown
            let size = label.sizeThatFits(NSSize(width: 560, height: 200))
            label.frame = NSRect(x: 10, y: 6, width: min(size.width, 560), height: min(size.height, 200))
            popover.contentSize = NSSize(width: label.frame.width + 20, height: label.frame.height + 12)
            popover.positioningRect = rect
            return
        }
        let label = NSTextField(labelWithAttributedString: shown)
        label.maximumNumberOfLines = 6
        label.preferredMaxLayoutWidth = 560
        label.isSelectable = false
        let size = label.sizeThatFits(NSSize(width: 560, height: 200))
        label.frame = NSRect(x: 10, y: 6, width: min(size.width, 560), height: min(size.height, 200))
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 20, height: label.frame.height + 12))
        content.view.addSubview(label)
        let popover = NSPopover()
        popover.contentViewController = content
        popover.behavior = .semitransient
        popover.animates = false
        popover.show(relativeTo: rect, of: textView, preferredEdge: textView.isFlipped ? .minY : .maxY)
        // The text keeps the keys.
        textView.window?.makeFirstResponder(textView)
        signaturePopover = popover
        signatureLabel = label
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

    fileprivate var fixButton: NSButton?
    func placeFixButton() {
        fixButton?.isHidden = true
        guard !isListOpen, !ghost.isShown, !problems.isEmpty, let controller, let view = controller.textView,
              let cursor = controller.cursorPositions.first?.range.location,
              let row = view.layoutManager.textLineForOffset(cursor),
              let issue = problems.first(where: { $0.start.line == row.index && $0.severity <= .warning }) else { return }
        let text = controller.text as NSString
        var end = min(row.range.upperBound, text.length)
        while end > row.range.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
        guard let rect = view.layoutManager.rectForOffset(end), rect.maxX + 30 < view.visibleRect.maxX else { return }
        let button = fixButton ?? NSButton(image: NSImage(systemSymbolName: "lightbulb.fill", accessibilityDescription: String(localized: "Quick fixes"))!,
                                          target: self, action: #selector(fixLine))
        button.isBordered = false
        button.contentTintColor = .systemYellow
        button.toolTip = issue.message
        button.frame = NSRect(x: rect.maxX + 7, y: rect.midY - 8, width: 18, height: 16)
        button.isHidden = false
        if button.superview !== view { view.addSubview(button) }
        fixButton = button
    }

    @objc private func fixLine() {
        guard let controller, let offset = controller.cursorPositions.first?.range.location,
              let row = controller.textView.layoutManager.textLineForOffset(offset),
              let issue = problems.first(where: { $0.start.line == row.index && $0.severity <= .warning }) else { return }
        showFixes(line: row.index, character: issue.start.character, offset: offset)
    }

    func showProblems() {
        defer { placeFixButton() }
        underlines?.invalidateHover()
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
        guard let textView = controller.textView else { return }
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
        let visible = problems.filter { $0.severity <= .warning }
        if visible.isEmpty {
            layer.marks = []
        } else {
            let index = DiagnosticLines(controller.text, problems: visible)
            layer.marks = visible.compactMap { problem in
                guard let range = index.range(for: problem) else { return nil }
                return (range, problem.severity == .error ? DebugMarks.errorColor : DebugMarks.warningColor)
            }
        }
        layer.textView = textView
        layer.language = self
        if layer.frame != textView.bounds { layer.frame = textView.bounds }
        layer.needsDisplay = true
    }

    private weak var underlines: ProblemUnderlines?

    // MARK: Text positions

    nonisolated static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" || character == "$" }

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
            let unit = text.character(at: index)
            if unit == 10 || unit == 13 {
                if unit == 13, index + 1 < min(offset, text.length), text.character(at: index + 1) == 10 { index += 1 }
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
            let unit = text.character(at: index)
            if unit == 10 || unit == 13 {
                if unit == 13, index + 1 < text.length, text.character(at: index + 1) == 10 { index += 1 }
                line += 1
            }
            index += 1
        }
        var end = index
        while end < text.length && text.character(at: end) != 10 && text.character(at: end) != 13 { end += 1 }
        return index + min(max(0, position.character), end - index)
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
        language.installShortcuts()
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
                    let keys: [Character: (String, UInt16)] = ["⏎": ("\r", 36), "⇥": ("\t", 48), "↓": ("\u{F701}", 125), "↑": ("\u{F700}", 126)]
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
        language.didEdit()
        language.snippetTextChanged()
        language.textChanged()
        // No AI suggestion while a snippet's places are being filled in or the list is open.
        if !language.hasServer || language.isInSnippet || language.isListOpen { language.ghost.stop() } else { language.ghost.textChanged(controller) }
    }

    func textViewDidChangeSelection(controller: TextViewController, newPositions: [CursorPosition]) {
        language.ghost.selectionChanged(controller)
        language.placeFixButton()
    }

    func destroy() {
        if let monitor = language.shortcutMonitor { NSEvent.removeMonitor(monitor); language.shortcutMonitor = nil }
        language.completionWindowDidClose()
        language.closeSignature()
        language.endSnippet()
        language.ghost.stop()
        language.fixButton?.removeFromSuperview()
    }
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
        if shownOffset == offset { return }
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
        invalidateHover()
    }

    func invalidateHover() {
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
            let rects: [CGRect]
            if range.length == 0 {
                // A missing token has a position, including at EOF. Never mark the next character.
                guard var caret = layout.rectForOffset(range.location) else { continue }
                caret.size.width = 7
                rects = [caret]
            } else {
                rects = layout.rectsFor(range: range)
            }
            for rect in rects where rect.intersects(dirtyRect.insetBy(dx: 0, dy: -4)) {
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
