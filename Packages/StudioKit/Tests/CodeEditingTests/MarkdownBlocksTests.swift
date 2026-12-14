import Testing
@testable import CodeEditing

@Suite struct MarkdownBlocksTests {
    @Test func aTrackersDescriptionBecomesBlocks() {
        let blocks = MarkdownBlock.parse("""
        ## Как проверить

        Исходные XML в базе — `retail-csi.Receipt`.

        | Чек | Offset | Сумма |
        | --- | --- | --- |
        | № 5 | 240 | 1 199 ₽ |
        | № 6 | 241 |

        1. Первый пункт
           продолжение
        2. Второй
          - вложенный

        ```json
        { "amount": 9998 }
        ```

        > цитата
        ---
        [Контракт](https://example.com/1) · [ОРП](https://example.com/2)
        """)
        #expect(blocks == [
            .heading(level: 2, text: "Как проверить"),
            .paragraph("Исходные XML в базе — `retail-csi.Receipt`."),
            .table(header: ["Чек", "Offset", "Сумма"], rows: [["№ 5", "240", "1 199 ₽"], ["№ 6", "241", ""]]),
            .item(marker: "1.", level: 0, text: "Первый пункт\nпродолжение"),
            .item(marker: "2.", level: 0, text: "Второй"),
            .item(marker: "•", level: 1, text: "вложенный"),
            .code(language: "json", text: "{ \"amount\": 9998 }"),
            .quote("цитата"),
            .rule,
            .paragraph("[Контракт](https://example.com/1) · [ОРП](https://example.com/2)"),
        ])
    }

    @Test func aLonePipeIsText() {
        #expect(MarkdownBlock.parse("a | b") == [.paragraph("a | b")])
        #expect(MarkdownBlock.parse("| a |\nnot a divider") == [.paragraph("| a |\nnot a divider")])
    }
}
