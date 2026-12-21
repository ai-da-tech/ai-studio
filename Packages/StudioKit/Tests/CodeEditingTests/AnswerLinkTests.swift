import CodeEditing
import Foundation
import Testing

@Test func linksInMarkdownAnswers() throws {
    let home = URL(filePath: "/Users/test", directoryHint: .isDirectory)
    let file = home.appending(path: "Downloads/Отчёт 1.md")
    for path in [file.absoluteString, file.path(), "~/Downloads/Отчёт%201.md", "sandbox:" + file.path()] {
        let answer = try AttributedString(markdown: "[Открыть файл](\(path))")
        let link = try #require(answer.runs.first?.link)
        #expect(AnswerLink(link, home: home) == .document(file))
    }
    #expect(AnswerLink(URL(string: "https://example.org/report")!) == .external)
    #expect(AnswerLink(URL(string: "file://other-host/path")!) == .unavailable)
    #expect(AnswerLink(URL(string: "file:///tmp/a%2520b.md#L3")!) == .document(URL(filePath: "/tmp/a%20b.md")))
}
