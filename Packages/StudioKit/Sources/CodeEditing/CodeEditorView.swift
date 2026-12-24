import AppKit
import CodeEditLanguages
@preconcurrency import CodeEditSourceEditor
import CodeEditTextView
import SwiftUI

/// A file in CodeEdit's source editor: tree-sitter highlighting for the file's language, line numbers, code
/// folding, a minimap, find and replace, bracket pairs — in the JetBrains New UI colours.
public struct CodeEditorView: View {
    @Environment(\.editorReadingMode) private var readingMode
    // Keep tree-sitter queries off the main thread when scrolling large documents.
    private static let configureHighlighting: Void = {
        TreeSitterClient.Constants.maxSyncContentLength = 64 * 1024
    }()

    @Binding var text: String
    let url: URL
    let isEditable: Bool
    let marks: DebugMarks?
    let language: EditorLanguage?
    @State private var state: SourceEditorState
    @State private var coordinators = Coordinators()
    @State private var history: EditorHistory
    private let saveFile: (() -> Void)?
    private let closeFile: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    // Settings → Editor.
    @AppStorage(EditorKeymap.storageKey) private var keymap = EditorKeymap()
    @AppStorage(EditorSettings.Key.fontName) private var fontName = ""
    @AppStorage(EditorSettings.Key.fontSize) private var fontSize = EditorSettings.Defaults.fontSize
    @AppStorage(EditorSettings.Key.lineHeight) private var lineHeight = EditorSettings.Defaults.lineHeight
    @AppStorage(EditorSettings.Key.letterSpacing) private var letterSpacing = EditorSettings.Defaults.letterSpacing
    @AppStorage(EditorSettings.Key.tabWidth) private var tabWidth = EditorSettings.Defaults.tabWidth
    @AppStorage(EditorSettings.Key.indentWithTabs) private var indentWithTabs = false
    @AppStorage(EditorSettings.Key.wrapLines) private var wrapLines = false
    @AppStorage(EditorSettings.Key.showMinimap) private var showMinimap = EditorSettings.Defaults.showMinimap
    @AppStorage(EditorSettings.Key.showFolding) private var showFolding = EditorSettings.Defaults.showFolding
    @AppStorage(EditorSettings.Key.showInvisibles) private var showInvisibles = false
    @AppStorage(EditorSettings.Key.columnGuide) private var columnGuide = EditorSettings.Defaults.columnGuide
    @AppStorage(EditorSettings.Key.bracketEmphasis) private var bracketEmphasis = EditorSettings.Defaults.bracketEmphasis

    /// `marks` shows breakpoints and where the program stopped, and reports clicks in the gutter.
    /// `language` brings a language server's completions, definitions and problems.
    public init(text: Binding<String>, url: URL, isEditable: Bool = true, marks: DebugMarks? = nil, language: EditorLanguage? = nil,
                history: EditorHistory? = nil, saveFile: (() -> Void)? = nil, closeFile: (() -> Void)? = nil) {
        _ = Self.configureHighlighting
        _text = text
        self.url = url
        self.isEditable = isEditable
        self.marks = marks
        self.language = language
        self.saveFile = saveFile
        self.closeFile = closeFile
        _history = State(initialValue: history ?? EditorHistory())
        language?.marks = marks
        _state = State(initialValue: EditorMemory.shared.state(of: url, text: text.wrappedValue))
    }

    public var body: some View {
        SourceEditor(
            $text,
            language: EditorLanguages.detect(url: url, text: text),
            configuration: SourceEditorConfiguration(
                appearance: .init(
                    theme: colorScheme == .dark ? JetBrainsTheme.dark : JetBrainsTheme.light,
                    font: EditorSettings.font(family: fontName, size: readingMode == .presentCode ? max(21, fontSize + 6) : fontSize),
                    lineHeightMultiple: min(max(lineHeight, 1), 2.5),
                    letterSpacing: min(max(letterSpacing, 0.8), 1.5),
                    wrapLines: wrapLines,
                    tabWidth: min(max(tabWidth, 1), 16),
                    bracketPairEmphasis: bracketPairEmphasis
                ),
                behavior: .init(
                    isEditable: isEditable,
                    indentOption: indentWithTabs ? .tab : .spaces(count: min(max(tabWidth, 1), 16)),
                    reformatAtColumn: columnGuide > 0 ? columnGuide : 80
                ),
                peripherals: .init(
                    showMinimap: showMinimap,
                    showReformattingGuide: columnGuide > 0,
                    showFoldingRibbon: showFolding,
                    invisibleCharactersConfiguration: InvisibleCharactersConfiguration(showSpaces: showInvisibles, showTabs: showInvisibles, showLineEndings: false),
                    codeSuggestionTriggerCharacters: language?.triggerCharacters ?? []
                )
            ),
            state: $state,
            highlightProviders: coordinators.highlighters(for: url),
            coordinators: coordinators.for(url: url, marks: marks, language: language, history: history, keymap: keymap, save: saveFile,
                                           close: closeFile, find: { [binding = $state] in binding.wrappedValue.findPanelVisible = true }),
            completionDelegate: language,
            jumpToDefinitionDelegate: language
        )
        // Views stopped clipping their contents by default in macOS 14; the editor's gutter and overscroll
        // would otherwise draw over the views above it. A layer mask keeps everything, minimap included, inside.
        .clipShape(Rectangle())
        // Each file has its own editor, which finds the file as it was left: the cursor, the scroll and what ⌘Z
        // takes back survive switching tabs, Git and the Tasks side, which make the editor anew.
        .id(url)
        .onChange(of: state) {
            EditorMemory.shared.keep(state, text: text, of: url)
            if let cursor = state.cursorPositions?.first, cursor.start.line > 0 {
                marks?.moved(cursor.start.line - 1, max(0, cursor.start.column - 1))
            }
        }
        .onChange(of: text) { EditorMemory.shared.keep(state, text: text, of: url) }
        .task(id: url) {
            // The scroll comes back once the text is laid out: set before, it stops at the top.
            guard let scroll = state.scrollPosition, scroll.y > 0 else { return }
            try? await Task.sleep(for: .milliseconds(150))
            state.scrollPosition = nil
            await Task.yield()
            state.scrollPosition = scroll
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if readingMode == nil { statusBar } }
    }

    /// Where the cursor is, at the editor's foot as Xcode shows it: line and column, and how much is selected.
    private var statusBar: some View {
        HStack(spacing: 12) {
            Spacer()
            if let cursor = state.cursorPositions?.first, cursor.start.line > 0 {
                if cursor.range.location != NSNotFound, cursor.range.length > 0 {
                    Text("\(cursor.range.length) selected")
                }
                Text("Line: \(cursor.start.line)  Col: \(cursor.start.column)")
                    .monospacedDigit()
                if (state.cursorPositions?.count ?? 0) > 1 {
                    Text("\(state.cursorPositions?.count ?? 0) cursors")
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var bracketPairEmphasis: BracketPairEmphasis? {
        let color = NSColor(srgbRed: 0.33, green: 0.54, blue: 0.97, alpha: 0.8)
        return switch EditorSettings.BracketStyle(rawValue: bracketEmphasis) ?? .flash {
        case .flash: .flash
        case .bordered: .bordered(color: color)
        case .underline: .underline(color: color)
        case .none: nil
        }
    }
}

/// Large jumps can pass dozens of screens faster than the minimap can apply their styles.
/// Keep small scrolls and typing immediate. Let CodeEdit retry skipped ranges if they become visible again.
@MainActor
private final class ScrollingHighlighter: HighlightProviding {
    private let parser = TreeSitterClient()
    private var revision = 0
    private var lastY: CGFloat?
    private var settleUntil = ContinuousClock.now

    func setUp(textView: TextView, codeLanguage: CodeLanguage) {
        revision &+= 1
        lastY = nil
        settleUntil = .now
        parser.setUp(textView: textView, codeLanguage: codeLanguage)
    }

    func willApplyEdit(textView: TextView, range: NSRange) {
        revision &+= 1
        settleUntil = .now
        parser.willApplyEdit(textView: textView, range: range)
    }

    func applyEdit(textView: TextView, range: NSRange, delta: Int,
                   completion: @escaping @MainActor (Result<IndexSet, Error>) -> Void) {
        parser.applyEdit(textView: textView, range: range, delta: delta, completion: completion)
    }

    func queryHighlightsFor(textView: TextView, range: NSRange,
                            completion: @escaping @MainActor (Result<[HighlightRange], Error>) -> Void) {
        let visible = textView.visibleRect
        if let lastY, visible.height > 0, abs(visible.minY - lastY) > visible.height,
           textView.documentRange.length > TreeSitterClient.Constants.maxSyncContentLength {
            let now = ContinuousClock.now
            // A burst may alternate between two split panes. Keep the first jump responsive.
            let repeating = now < settleUntil + .milliseconds(150)
            settleUntil = now + .milliseconds(repeating ? 260 : 120)
        }
        lastY = visible.minY
        guard settleUntil > .now else {
            parser.queryHighlightsFor(textView: textView, range: range, completion: completion)
            return
        }
        Task { [weak self, weak textView, revision, settleUntil] in
            try? await Task.sleep(until: settleUntil, clock: .continuous)
            guard let self, let textView, revision == self.revision, settleUntil == self.settleUntil,
                  NSMaxRange(range) <= textView.documentRange.length else {
                completion(.failure(HighlightProvidingError.operationCancelled))
                return
            }
            self.parser.queryHighlightsFor(textView: textView, range: range, completion: completion)
        }
    }
}

/// The editor's coordinators. CodeEdit keeps them weakly, so the view holds them for as long as it shows its file.
@MainActor
private final class Coordinators {
    private let commands = EditorCommandCoordinator()
    private var marks: DebugMarksCoordinator?
    private var language: EditorLanguageCoordinator?
    private var vue: VueHighlightProvider?
    private lazy var standard = ScrollingHighlighter()

    /// Vue's own highlighter for a `.vue` file; CodeEdit's tree-sitter for the rest.
    func highlighters(for url: URL) -> [any HighlightProviding]? {
        guard url.pathExtension.lowercased() == "vue" else { return [standard] }
        if vue == nil { vue = VueHighlightProvider() }
        return vue.map { [$0] }
    }

    func `for`(url: URL, marks: DebugMarks?, language: EditorLanguage?, history: EditorHistory, keymap: EditorKeymap,
               save: (() -> Void)?, close: (() -> Void)?, find: @escaping () -> Void) -> [any TextViewCoordinator] {
        commands.keymap = keymap
        commands.marks = marks
        commands.ext = url.pathExtension.lowercased()
        commands.find = find
        commands.history = history
        commands.save = save
        commands.close = close
        if self.marks?.marks !== marks { self.marks = marks.map(DebugMarksCoordinator.init) }
        if self.language?.language !== language { self.language = language.map(EditorLanguageCoordinator.init) }
        return [commands as (any TextViewCoordinator)?, self.marks, self.language].compactMap { $0 }
    }
}

/// The editor colours of JetBrains New UI: Dark and Light. On the main actor, where the editor is: CodeEdit's
/// theme type isn't `Sendable`.
@MainActor
public enum JetBrainsTheme {
    public static let dark = EditorTheme(
        text: .init(color: rgb(0xBCBEC4)),
        insertionPoint: rgb(0xCED0D6),
        invisibles: .init(color: rgb(0x6F737A)),
        background: rgb(0x1E1F22),
        lineHighlight: rgb(0x26282E),
        selection: rgb(0x214283),
        keywords: .init(color: rgb(0xCF8E6D)),
        commands: .init(color: rgb(0x56A8F5)),
        types: .init(color: rgb(0x6FAFBD)),
        attributes: .init(color: rgb(0xB3AE60)),
        variables: .init(color: rgb(0xC77DBB)),
        values: .init(color: rgb(0xC77DBB)),
        numbers: .init(color: rgb(0x2AACB8)),
        strings: .init(color: rgb(0x6AAB73)),
        characters: .init(color: rgb(0x6AAB73)),
        comments: .init(color: rgb(0x7A7E85), italic: true)
    )

    public static let light = EditorTheme(
        text: .init(color: rgb(0x080808)),
        insertionPoint: rgb(0x000000),
        invisibles: .init(color: rgb(0xADADAD)),
        background: rgb(0xFFFFFF),
        lineHighlight: rgb(0xF5F8FE),
        selection: rgb(0xA6D2FF),
        keywords: .init(color: rgb(0x0033B3)),
        commands: .init(color: rgb(0x00627A)),
        types: .init(color: rgb(0x008080)),
        attributes: .init(color: rgb(0x9E880D)),
        variables: .init(color: rgb(0x871094)),
        values: .init(color: rgb(0x871094)),
        numbers: .init(color: rgb(0x1750EB)),
        strings: .init(color: rgb(0x067D17)),
        characters: .init(color: rgb(0x067D17)),
        comments: .init(color: rgb(0x8C8C8C), italic: true)
    )

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

/// Cursor and scroll survive closing a file. Undo history belongs to the open buffer.
@MainActor
final class EditorMemory {
    static let shared = EditorMemory()
    private var states: [URL: SourceEditorState] = [:]
    private var texts: [URL: Int] = [:]

    func state(of url: URL, text: String) -> SourceEditorState {
        guard let kept = texts[url], kept == text.hashValue else {
            states[url]?.cursorPositions = nil
            return states[url].map { SourceEditorState(scrollPosition: $0.scrollPosition) } ?? SourceEditorState()
        }
        // The find panel opens anew only when asked.
        var state = states[url] ?? SourceEditorState()
        state.findPanelVisible = nil
        return state
    }

    func keep(_ state: SourceEditorState, text: String, of url: URL) {
        states[url] = state
        texts[url] = text.hashValue
    }
}
