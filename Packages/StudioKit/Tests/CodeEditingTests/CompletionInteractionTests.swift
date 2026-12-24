import AppKit
@testable import CodeEditing
import CodeEditSourceEditor
import Testing

@Suite struct CompletionInteractionTests {
    @Test @MainActor func selectionAndProposalInNativeEditor() throws {
        _ = NSApplication.shared
        let history = EditorHistory()
        let commands = EditorCommandCoordinator()
        let marks = DebugMarks()
        commands.history = history
        commands.marks = marks
        let text = "call(foo, foo)"
        let editor = TextViewController(string: text, language: .swift,
            configuration: .init(appearance: .init(theme: JetBrainsTheme.dark, font: .monospacedSystemFont(ofSize: 13, weight: .regular), wrapLines: false)),
            cursorPositions: [], highlightProviders: [], coordinators: [commands])
        _ = editor.view
        editor.textView.setText(text)
        marks.controller = editor
        commands.controllerDidAppear(controller: editor)
        defer { commands.destroy() }
        let range = NSRange(location: 5, length: 3)
        editor.setCursorPositions([CursorPosition(range: range)])
        #expect(commands.run(.expand, in: editor))
        #expect(editor.cursorPositions.first?.range == NSRange(location: 5, length: 8))
        #expect(commands.run(.shrink, in: editor))
        #expect(editor.cursorPositions.first?.range == range)
        marks.runEditorAction?(.nextMatch)
        #expect(editor.cursorPositions.map(\.range.location).sorted() == [5, 10])
        #expect(!commands.perform(.delete, in: editor))
        editor.setCursorPositions([CursorPosition(range: range)])
        #expect(!marks.replace(range, with: "x", expected: "outdated"))
        #expect(marks.replace(range, with: "bar", expected: text))
        #expect(editor.text == "call(bar, foo)")
        #expect(commands.perform("z", shifted: false, in: editor.textView))
        #expect(editor.text == text)
    }

    @Test @MainActor func undoSurvivesReopeningATabButNotReplacingItsText() {
        _ = NSApplication.shared
        let history = EditorHistory()
        let commands = EditorCommandCoordinator()
        commands.history = history
        func make(_ text: String) -> TextViewController {
            let controller = TextViewController(string: text, language: .swift,
                configuration: .init(appearance: .init(theme: JetBrainsTheme.dark, font: .monospacedSystemFont(ofSize: 13, weight: .regular), wrapLines: false)),
                cursorPositions: [], highlightProviders: [], coordinators: [commands])
            _ = controller.view
            controller.textView.setText(text)
            commands.controllerDidAppear(controller: controller)
            return controller
        }
        let first = make("abc")
        first.textView.replaceCharacters(in: NSRange(location: 3, length: 0), with: "d")
        #expect(first.text == "abcd")
        commands.controllerDidDisappear(controller: first)
        let second = make("abcd")
        defer { commands.destroy() }
        var actions: [String] = []
        commands.save = { actions.append("save") }
        commands.close = { actions.append("close") }
        #expect(EditorCommandCoordinator.key("я", code: 6) == "z")
        #expect(EditorCommandCoordinator.key("y", code: 6) == "y")
        #expect(commands.perform(EditorCommandCoordinator.key("ы", code: 1), shifted: false, in: second.textView))
        #expect(commands.perform("z", shifted: false, in: second.textView))
        #expect(second.text == "abc")
        #expect(commands.perform("z", shifted: true, in: second.textView))
        #expect(second.text == "abcd")
        #expect(!commands.perform("s", shifted: true, in: second.textView))
        #expect(commands.perform("w", shifted: false, in: second.textView))
        #expect(actions == ["save", "close"])
        #expect(commands.perform("a", shifted: false, in: second.textView))
        #expect(second.cursorPositions.first?.range.length == 4)
        #expect(commands.perform(.duplicate, in: second))
        #expect(second.text == "abcdabcd")
        #expect(second.cursorPositions.first?.range == NSRange(location: 4, length: 4))
        #expect(commands.perform("z", shifted: false, in: second.textView))
        #expect(second.text == "abcd")
        commands.controllerDidDisappear(controller: second)
        let external = make("new disk contents")
        #expect(external.textView.undoManager?.canUndo == false)
    }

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
