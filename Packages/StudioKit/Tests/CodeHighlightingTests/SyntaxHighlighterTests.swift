import CodeHighlighting
import Foundation
import Testing

private func tokens(_ source: String, _ language: SyntaxLanguage) async throws -> [String: SyntaxToken] {
    let spans = try await SyntaxHighlighter().spans(in: source, language: language)
    var result: [String: SyntaxToken] = [:]
    for span in spans { result[(source as NSString).substring(with: span.range)] = span.token }
    return result
}

@Test func swiftKeywordsStringsCommentsAndNumbers() async throws {
    let found = try await tokens("let answer = \"yes\" // why\nfunc f() -> Int { 42 }", .swift)
    #expect(found["let"] == .keyword)
    #expect(found["func"] == .keyword)
    #expect(found["// why"] == .comment)
    #expect(found["42"] == .number)
    #expect(found.contains { $0.value == .string })
}

@Test(arguments: SyntaxLanguage.allCases)
func everyLanguageHasHighlightQueries(language: SyntaxLanguage) async throws {
    let samples: [SyntaxLanguage: String] = [
        .swift: "import Foundation", .go: "package main", .rust: "fn main() {}", .typescript: "const x: number = 1",
        .tsx: "const a = <div>hi</div>", .json: #"{"a": true}"#, .markdown: "# Title\n\nText",
    ]
    let spans = try await SyntaxHighlighter().spans(in: samples[language]!, language: language)
    #expect(!spans.isEmpty)
}

@Test func languagesByExtension() {
    #expect(SyntaxLanguage(fileExtension: "Swift") == .swift)
    #expect(SyntaxLanguage(fileExtension: "jsx") == .tsx)
    #expect(SyntaxLanguage(fileExtension: "xcstrings") == .json)
    #expect(SyntaxLanguage(fileExtension: "png") == nil)
}

@Test func capturesFoldIntoTokens() {
    #expect(SyntaxToken(capture: "function.method.call") == .function)
    #expect(SyntaxToken(capture: "variable.builtin") == .keyword)
    #expect(SyntaxToken(capture: "variable") == nil)
    #expect(SyntaxToken(capture: "text.title") == .heading)
    #expect(SyntaxToken(capture: "boolean") == .keyword)
}

