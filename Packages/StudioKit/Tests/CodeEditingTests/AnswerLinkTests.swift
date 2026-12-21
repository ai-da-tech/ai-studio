import CodeEditing
import Foundation
import Testing

@Test func relativeArtifactLinks() throws {
    let apk = "./apps/frontend/build/app/outputs/Taina-21.12-1.0.35+34-unsigned.apk"
    for line in ["Собрал \(apk).", "[Открыть файл](\(apk))", "Файл \u{60}\(apk)\u{60}"] {
        let text = try AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let url = try #require(AnswerLink.linkingPaths(text).runs.compactMap(\.link).first)
        #expect(AnswerLink(url) == .relative(apk))
    }
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let roots = ["repo1", "repo2"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    for folder in roots {
        let file = folder.appending(path: apk)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
    }
    #expect(AnswerLink.matches(apk, roots: roots).count == 2)
    #expect(AnswerLink.matches(apk, roots: [roots[0]]).first?.lastPathComponent == "Taina-21.12-1.0.35+34-unsigned.apk")
    #expect(AnswerLink.matches("./missing.apk", roots: roots).isEmpty)
    #expect(AnswerLink.matches("../repo2/" + apk, roots: [roots[0]]).isEmpty)
    try manager.createSymbolicLink(at: roots[0].appending(path: "escape"), withDestinationURL: roots[1])
    #expect(AnswerLink.matches("./escape/" + apk, roots: [roots[0]]).isEmpty)
    let spaced = try #require(URL(string: "./my%20file.apk"))
    #expect(AnswerLink(spaced) == .relative("./my file.apk"))
}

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
