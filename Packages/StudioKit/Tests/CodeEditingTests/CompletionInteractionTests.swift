import AppKit
@testable import CodeEditing
import CodeEditSourceEditor
import Testing

@Suite struct CompletionInteractionTests {
    @Test func projectSources() {
        #expect(ProjectCompletion.context("import x from './lib/fo", extension: "ts")?.source == .directory("./lib/"))
        #expect(ProjectCompletion.context("process.env.US", extension: "js")?.source == .environment)
        #expect(ProjectCompletion.context("os.getenv('HO", extension: "py")?.prefix == "HO")
        #expect(ProjectCompletion.context("<p class=\"one card-he", extension: "html")?.prefix == "card-he")
        #expect(ProjectCompletion.context("href=\"https://site", extension: "html") == nil)
        #expect(ProjectCompletion.closingTag(before: "<div class=\"top\"", after: "", extension: "html") == "</div>")
        for tag in ["<img", "</p", "<input", "<div/", "<!--", "<p title=\""] {
            #expect(ProjectCompletion.closingTag(before: tag, after: "", extension: "html") == nil)
        }
        #expect(ProjectCompletion.closingTag(before: "<p", after: "</p>", extension: "html") == nil)
    }

    @Test func largeFileWindow() {
        let text = (String(repeating: "let count = 10\n", count: 500_000) + "localCounter loc") as NSString
        let elapsed = ContinuousClock().measure {
            for _ in 0..<20 {
                let items = LocalCompletions.words(in: text, start: text.length - 3, end: text.length, excluding: [])
                #expect(EditorLanguage.ranked(items, typed: "loc").first?.label == "localCounter")
            }
        }
        print("20 local completions at EOF, 500001 lines: \(elapsed)")
    }

    @Test @MainActor func undoRedoCompletionWithImport() throws {
        _ = NSApplication.shared
        let editor = EditorLanguage()
        let position = CursorPosition(range: NSRange(location: 2, length: 0))
        let view = TextViewController(string: "pr", language: .swift,
            configuration: .init(appearance: .init(theme: JetBrainsTheme.dark, font: .monospacedSystemFont(ofSize: 13, weight: .regular), wrapLines: false)),
            cursorPositions: [position], highlightProviders: [])
        _ = view.view
        editor.controller = view
        var item = EditorCompletion(label: "print", detail: nil, documentation: nil, insert: "print(${1:value})$0", kind: 3)
        item.isSnippet = true
        item.extraEdits = [EditorEdit(range: EditorRange(startLine: 0, startCharacter: 0, endLine: 0, endCharacter: 0), text: "import Foundation\n")]
        editor.completionWindowApplyCompletion(item: EditorLanguage.Suggestion(completion: item), textView: view, cursorPosition: position)
        defer { editor.endSnippet() }
        let undo = try #require(view.textView.undoManager)
        #expect(view.text == "import Foundation\nprint(value)")
        undo.undo()
        #expect(view.text == "pr")
        undo.redo()
        #expect(view.text == "import Foundation\nprint(value)")
    }
}
