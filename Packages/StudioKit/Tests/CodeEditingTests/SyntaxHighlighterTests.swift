@testable import CodeEditing
import Foundation
import Testing

/// Each line's coloured stretches as text, by kind.
private func coloured(_ text: String, _ lines: [[SyntaxRun]]) -> [[SyntaxKind: String]] {
    let sources = text.split(separator: "\n", omittingEmptySubsequences: false).map { Array($0.utf16) }
    return zip(sources, lines).map { utf16, runs in
        var found: [SyntaxKind: String] = [:]
        for run in runs where run.range.upperBound <= utf16.count {
            found[run.kind] = String(decoding: Array(utf16[run.range]), as: UTF16.self)
        }
        return found
    }
}

@Test func goCodeIsColouredLineByLine() {
    let text = "package main\n\n// Says hi.\nfunc main() {\n\tprintln(\"hi\", 42)\n}\n"
    let lines = SyntaxHighlighter.lines(of: text, url: URL(filePath: "/tmp/main.go"))
    #expect(lines.count == 7)
    let found = coloured(text, lines)
    #expect(found[0][.keyword] == "package")
    #expect(found[2][.comment] == "// Says hi.")
    #expect(found[3][.keyword] == "func")
    #expect(found[4][.string] == "\"hi\"")
    #expect(found[4][.number] == "42")
    let plain = SyntaxHighlighter.lines(of: "just text", url: URL(filePath: "/tmp/notes.unknownext"))
    #expect(plain.allSatisfy { $0.isEmpty })
}

/// The databases' SQL console colours its statement with this grammar.
@Test func sqlIsColoured() {
    let text = "SELECT name, 42 FROM users -- all\nWHERE city = 'Riga'"
    let found = coloured(text, SyntaxHighlighter.lines(of: text, url: URL(filePath: "statement.sql")))
    #expect(found[0][.keyword] != nil)
    #expect(found[0][.type] == "users")
    #expect(found[0][.comment] == "-- all")
    #expect(found[1][.string] == "'Riga'")
}
