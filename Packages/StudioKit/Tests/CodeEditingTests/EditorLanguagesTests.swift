import CodeEditLanguages
@testable import CodeEditing
import Foundation
import Testing

/// The tree-sitter grammar a file gets; JSX and TSX share JavaScript's and TypeScript's.
private func language(_ path: String, _ text: String = "") -> String {
    EditorLanguages.detect(url: URL(filePath: "/repo/" + path), text: text).tsName
}

@Test(arguments: [
    ("main.go", "go"), ("go.mod", "go-mod"),
    ("engine.cpp", "cpp"), ("engine.cxx", "cpp"), ("engine.hpp", "cpp"), ("engine.hh", "cpp"), ("util.c", "c"),
    ("lib.rs", "rust"), ("Cargo.toml", "toml"),
    ("app.ts", "typescript"), ("App.tsx", "typescript"), ("index.js", "javascript"), ("server.mjs", "javascript"), ("View.jsx", "javascript"),
    ("main.py", "python"), ("stubs.pyi", "python"),
    ("Program.cs", "c-sharp"), ("script.csx", "c-sharp"),
    ("main.dart", "dart"), ("pubspec.yaml", "yaml"), ("app_en.arb", "json"),
    ("docker-compose.yml", "yaml"), ("ci.yaml", "yaml"),
    ("Dockerfile", "dockerfile"), ("Dockerfile.dev", "dockerfile"), ("api.dockerfile", "dockerfile"), ("Containerfile", "dockerfile"),
    ("Makefile", "bash"), ("GNUmakefile", "bash"), ("rules.mk", "bash"),
    ("build.sh", "bash"), (".env.local", "bash"), ("tsconfig.jsonc", "json"),
    ("testdata/gift-card-sale.xml", "html"), ("pom.xml", "html"), ("Info.plist", "html"), ("App.csproj", "html"),
])
func filesGetTheirLanguage(path: String, expected: String) {
    #expect(language(path) == expected)
}

@Test func aShebangNamesTheLanguageOfAFileWithoutExtension() {
    #expect(language("bin/tool", "#!/usr/bin/env python3\nprint('hi')\n") == "python")
}

@Suite struct CompletionRankingTests {
    static func item(_ label: String) -> EditorCompletion {
        EditorCompletion(label: label, detail: nil, documentation: nil, insert: label, kind: 3)
    }

    @Test func prefixThenContainsThenLettersInOrder() {
        let items = ["Fprintln", "Sprint", "Println", "Print", "Errorf"].map(Self.item)
        #expect(EditorLanguage.ranked(items, typed: "pri").map(\.label) == ["Println", "Print", "Fprintln", "Sprint"])
        #expect(EditorLanguage.ranked(items, typed: "prl").map(\.label) == ["Println", "Fprintln"])
        #expect(EditorLanguage.ranked(items, typed: "").count == 5)
        #expect(EditorLanguage.ranked(items, typed: "xyz").isEmpty)
    }
}

@Suite struct MarkdownHTMLTests {
    @Test func htmlInAReadmeShowsAsGitHubShowsIt() {
        let html = MarkdownHTML.body("<p align=\"center\"><img src=\"docs/icon.png\" width=\"128\" alt=\"Icon\" onerror=\"x()\"></p>\n\n<h1 align=\"center\">Title</h1>\n\nText with <kbd>⌘S</kbd> and <script>alert(1)</script> and <a href=\"javascript:x()\">bad</a> <a href=\"docs/a.md\">good</a>.\n")
        #expect(html.contains("<p align=\"center\"><img src=\"docs/icon.png\" width=\"128\" alt=\"Icon\"></p>"))
        #expect(html.contains("<h1 align=\"center\">Title</h1>"))
        #expect(html.contains("<kbd>⌘S</kbd>"))
        #expect(!html.contains("onerror"))
        #expect(!html.contains("<script"))
        #expect(html.contains("&lt;script&gt;"))
        #expect(!html.contains("javascript:"))
        #expect(html.contains("<a href=\"docs/a.md\">good</a>"))
    }

    @Test func blocksAndInlineStyles() {
        let html = MarkdownHTML.body("# Title\n\nSome *soft* and **bold** `code` [link](docs/a.md).\n\n- one\n- two\n\n1. first\n\n> quoted\n\n```swift\nlet a = 1 < 2\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n---\n\n![logo](img/logo.png)\n")
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<em>soft</em>") && html.contains("<strong>bold</strong>") && html.contains("<code>code</code>"))
        #expect(html.contains("<a href=\"docs/a.md\">link</a>"))
        #expect(html.contains("<ul>\n<li><p>one</p>") || html.contains("<ul><li><p>one</p>"), "\(html)")
        #expect(html.contains("<ol>"))
        #expect(html.contains("<blockquote><p>quoted</p>"))
        #expect(html.contains("<pre><code class=\"language-swift\">let a = 1 &lt; 2"))
        #expect(html.contains("<thead><tr><th>A</th><th>B</th></tr></thead>"), "\(html)")
        #expect(html.contains("<td>1</td><td>2</td>"))
        #expect(html.contains("<hr>"))
        #expect(html.contains("<img src=\"img/logo.png\" alt=\"logo\">"))
    }
}

@Suite struct OpenAPISpecTests {
    @Test func knowsDescriptionsByTheirStart() {
        #expect(OpenAPISpec.isSpec(fileName: "api.yaml", text: "# Users\nopenapi: 3.1.0\ninfo:\n  title: Users\n"))
        #expect(OpenAPISpec.isSpec(fileName: "swagger.yml", text: "swagger: \"2.0\"\n"))
        #expect(OpenAPISpec.isSpec(fileName: "api.json", text: "{\n  \"openapi\": \"3.0.3\",\n  \"info\": {}\n}"))
        #expect(!OpenAPISpec.isSpec(fileName: "config.yaml", text: "name: app\nopenapi_enabled: true\n"))
        #expect(!OpenAPISpec.isSpec(fileName: "package.json", text: "{\"name\": \"x\"}"))
        #expect(!OpenAPISpec.isSpec(fileName: "notes.md", text: "openapi: 3"))
    }

    @Test func theDescriptionCantCloseTheScript() {
        let page = OpenAPISpec.page("openapi: 3.0.0\ninfo:\n  description: \"</script><b>\"\n", fileName: "api.yaml", bundle: "var SwaggerUIBundle;", css: "")
        #expect(!page.contains("\"</script><b>"))
        #expect(page.contains("application/yaml"))
    }
}

@Suite struct RichCompletionTests {
    @Test func snippetsBecomeTextWithTheCursorAtTheFirstPlace() {
        let call = Snippet.expand("Println(${1:a ...any})$0")
        #expect(call.text == "Println(a ...any)")
        #expect(call.selection == NSRange(location: 8, length: 8))
        let empty = Snippet.expand("foo($1)")
        #expect(empty.text == "foo()" && empty.selection == NSRange(location: 4, length: 0))
        let end = Snippet.expand("return $0;")
        #expect(end.text == "return ;" && end.selection == NSRange(location: 7, length: 0))
        let choice = Snippet.expand("${1|public,private|} var ${2:name}")
        #expect(choice.text == "public var name" && choice.selection == NSRange(location: 0, length: 6))
        let nested = Snippet.expand("for ${1:i} in ${2:0..<${3:n}} {\n\t$0\n}")
        #expect(nested.text == "for i in 0..<n {\n\t\n}")
        #expect(Snippet.expand("cost \\$5 ${TM_FILENAME}x").text == "cost $5 x")
        #expect(Snippet.expand("plain").selection == NSRange(location: 5, length: 0))
    }

    @Test func wordStartsMatchAndChosenItemsComeFirst() {
        let items = ["getName", "getByName", "gbnHelper", "toString"].map { EditorCompletion(label: $0, detail: nil, documentation: nil, insert: $0, kind: 2) }
        #expect(EditorLanguage.ranked(items, typed: "gBN").map(\.label) == ["gbnHelper", "getByName"])
        #expect(EditorLanguage.humps("URL_PATH") == "up" && EditorLanguage.humps("getByName") == "gbn")
        #expect(EditorLanguage.ranked(items, typed: "get", recent: ["getByName"]).map(\.label) == ["getByName", "getName"])
        var filtered = EditorCompletion(label: "• vector", detail: nil, documentation: nil, insert: "vector", kind: 7)
        filtered.filterText = "vector"
        #expect(EditorLanguage.ranked([filtered], typed: "vec").count == 1)
    }
}

@Suite struct SnippetPlacesAndDocsTests {
    @Test func tabGoesThroughThePlacesThenTheEnd() {
        let places = Snippet.places("for ${1:i} in ${2:items} {\n\t$0\n}")
        #expect(places.text == "for i in items {\n\t\n}")
        #expect(places.stops == [NSRange(location: 4, length: 1), NSRange(location: 9, length: 5), NSRange(location: 18, length: 0)])
        #expect(Snippet.places("print($1)").stops == [NSRange(location: 6, length: 0), NSRange(location: 7, length: 0)])
    }

    @Test func documentationShowsItsCodeApartAndItsProsePlain() {
        let docs = CompletionDocs.split("```swift\nfunc hasPrefix(_ prefix: String) -> Bool\n```\n# Returns\n**True** if the string starts with `prefix`; see [the guide](https://x.y).\n\n\n- one")
        #expect(docs.code == "func hasPrefix(_ prefix: String) -> Bool")
        #expect(docs.text == "Returns\nTrue if the string starts with prefix; see the guide.\n\n• one")
        #expect(CompletionDocs.split("Plain words.").code == nil)
    }
}
