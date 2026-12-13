import Foundation
import Testing
@testable import TaskSources

@Suite struct JiraMarkdownTests {
    private func json(_ value: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    @Test func markdownBecomesJirasBlocks() throws {
        let document = JiraMarkdown.document("""
        # Checkout fails

        Steps, **in order**:
        1. Open the cart
        2. Pay with `card`
           - twice

        - see [the log](https://logs.example/1)

        > it worked yesterday

        ```swift
        let x = 1
        ```
        """)
        let blocks = try #require(document["content"] as? [[String: Any]])
        #expect(blocks.map { $0["type"] as? String } == ["heading", "paragraph", "orderedList", "bulletList", "blockquote", "codeBlock"])
        #expect(json(blocks[1]).contains(#"{"marks":[{"type":"strong"}],"text":"in order","type":"text"}"#))
        let ordered = try #require(blocks[2]["content"] as? [[String: Any]])
        #expect(ordered.count == 2)
        #expect(json(ordered[1]).contains(#""type":"bulletList""#), "the nested list goes into its item")
        #expect(json(ordered[1]).contains(#"{"marks":[{"type":"code"}],"text":"card","type":"text"}"#))
        #expect(json(blocks[3]).contains(#"{"marks":[{"attrs":{"href":"https:\/\/logs.example\/1"},"type":"link"}],"text":"the log","type":"text"}"#))
        #expect(json(blocks[5]) == #"{"attrs":{"language":"swift"},"content":[{"text":"let x = 1","type":"text"}],"type":"codeBlock"}"#)
    }

    @Test func plainTextAndStrayMarksStayText() {
        #expect(json(JiraMarkdown.inline("2 * 3 = 6, snake_case_name and a * star")) == #"[{"text":"2 * 3 = 6, snake_case_name and a * star","type":"text"}]"#)
        #expect(json(JiraMarkdown.inline("*one* and ***both***")) == #"[{"marks":[{"type":"em"}],"text":"one","type":"text"},{"text":" and ","type":"text"},{"marks":[{"type":"strong"},{"type":"em"}],"text":"both","type":"text"}]"#)
        let lines = JiraMarkdown.document("first line\nsecond line")
        #expect(json(lines) == #"{"content":[{"content":[{"text":"first line","type":"text"},{"type":"hardBreak"},{"text":"second line","type":"text"}],"type":"paragraph"}],"type":"doc","version":1}"#)
    }

    @Test func jirasBlocksReadBackAsMarkdown() {
        let source = """
        ## Plan

        Do **this** first, then *that* — see [docs](https://docs.example).
        - one
          - deeper
        - two

        1. first
        2. second

        > quoted

        ```sh
        make test
        ```
        """
        let text = JiraMarkdown.markdown(JiraMarkdown.document(source))
        #expect(text == """
        ## Plan

        Do **this** first, then *that* — see [docs](https://docs.example).

        - one
          - deeper
        - two

        1. first
        2. second

        > quoted

        ```sh
        make test
        ```

        """)
    }
}

/// Jira marks each piece of text, and code inside bold comes without the bold: the bold runs across it, spaces
/// stay outside the delimiters, and `@` before a mention isn't doubled (a comment on RD-490, 2026-12-11).
@Test func boldRunsAcrossCodeAndMentionsAreSingle() {
    func text(_ value: String, _ marks: String...) -> [String: Any] {
        ["type": "text", "text": value, "marks": marks.map { ["type": $0] }]
    }
    let doc: [String: Any] = ["type": "doc", "content": [
        ["type": "paragraph", "content": [text("@"), ["type": "mention", "attrs": ["text": "@Andrey Samarin"]] as [String: Any]]],
        ["type": "paragraph", "content": [
            text("Если пуст ", "strong"), text("digift.code.id", "code"), text(" или ", "strong"),
            text("digift.card.number", "code"), text(", переводить весь чек в ошибку.", "strong"),
        ]],
        ["type": "paragraph", "content": [text("cardDesignId", "code"), text(" — передавать ", "strong"), text("\"\"", "code"), text(".", "strong")]],
        ["type": "paragraph", "content": [text("plain "), text("bold", "strong"), text(" and "), text("both", "strong", "em"), text(" end")]],
    ]]
    #expect(JiraMarkdown.markdown(doc) == """
    @Andrey Samarin

    **Если пуст `digift.code.id` или `digift.card.number`, переводить весь чек в ошибку.**

    `cardDesignId` **— передавать `""`.**

    plain **bold** and ***both*** end

    """)
}
