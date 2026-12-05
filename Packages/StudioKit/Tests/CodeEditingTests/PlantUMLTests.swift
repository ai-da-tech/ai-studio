import CodeEditing
import Foundation
import Testing
import Updates

@Suite struct PlantUMLTests {
    /// A stand-in for plantuml: one `<svg>` per `@startuml` it reads, holding the diagram's first line; a line
    /// `boom` makes it fail the way PlantUML does on a broken diagram it can't draw.
    static func fake() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plantuml-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "plantuml")
        try Data("""
        #!/bin/sh
        [ "$1 $2" = "--svg --pipe" ] || { echo "bad arguments: $*" >&2; exit 2; }
        input=$(cat)
        case "$input" in *boom*) echo "Syntax Error? (line 2)" >&2; exit 200;; esac
        printf '%s\\n' "$input" | awk '/^@startuml/{getline; printf "<?xml version=\\"1.0\\"?><svg xmlns=\\"http://www.w3.org/2000/svg\\"><text>%s</text></svg>", $0}'

        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))
        return script
    }

    @Test func diagramsBecomeSVG() async throws {
        let plantuml = try Self.fake()
        defer { try? FileManager.default.removeItem(at: plantuml.deletingLastPathComponent()) }
        let one = try await PlantUML.render("Alice -> Bob: hi", with: plantuml)
        #expect(one == ["<svg xmlns=\"http://www.w3.org/2000/svg\"><text>Alice -> Bob: hi</text></svg>"])
        let two = try await PlantUML.render("@startuml\nA -> B\n@enduml\n@startuml\nC -> D\n@enduml", with: plantuml)
        #expect(two.count == 2)
        #expect(two[1].contains("C -> D"))
        await #expect(throws: PlantUML.RenderError("Syntax Error? (line 2)")) {
            try await PlantUML.render("boom", with: plantuml)
        }
    }

    @Test func markdownBlocksAreDrawnInPlace() async {
        let html = MarkdownHTML.body("Text\n\n```plantuml\nA -> B: \"x\" & <y>\n```\n\n```swift\nlet a = 1\n```\n")
        let page = await PlantUML.embed(in: html) { source in
            source == "A -> B: \"x\" & <y>\n" ? "<svg>drawn</svg>" : nil
        }
        #expect(page.contains("<div class=\"diagram\"><svg>drawn</svg></div>"))
        #expect(page.contains("<code class=\"language-swift\">"))
        #expect(!page.contains("language-plantuml"))
        let kept = await PlantUML.embed(in: html) { _ in nil }
        #expect(kept == html)
    }

    @Test func theReleaseForThisMac() {
        let tool = PlantUML.tool(in: FileManager.default.temporaryDirectory.appending(path: "none"))
        #expect(tool.assetName("v1.2026.10") == "native-plantuml-macos-arm64-1.2026.10.zip")
        let json: [String: Any] = ["tag_name": "v1.2026.10", "html_url": "https://github.com/plantuml/plantuml/releases/tag/v1.2026.10", "assets": [
            ["name": "plantuml-1.2026.10.jar", "browser_download_url": "https://example.com/a.jar", "digest": "sha256:" + String(repeating: "a", count: 64)],
            ["name": "native-plantuml-macos-arm64-1.2026.10.zip", "browser_download_url": "https://example.com/b.zip",
             "digest": "sha256:" + String(repeating: "b", count: 64), "size": 10],
        ]]
        let release = tool.release(in: json)
        #expect(release?.archive.lastPathComponent == "b.zip")
        #expect(PlantUML.isDiagram(fileName: "flow.PUML"))
        #expect(!PlantUML.isDiagram(fileName: "flow.md"))
    }
}
