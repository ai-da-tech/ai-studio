import Testing
@testable import StudioArt

@Suite struct FileLookTests {
    @Test func languagesHaveTheirBadges() {
        #expect(FileLook.of("main.go") == .badge("GO", color: 0x00ADD8))
        #expect(FileLook.of("App.SWIFT") == .symbol("swift", color: 0xF05138))
        #expect(FileLook.of("index.js") == .badge("JS", color: 0xF0DB4F, darkText: true))
        #expect(FileLook.of("types.d.ts") == .badge("TS", color: 0x3178C6))
        #expect(FileLook.of("a.cpp") == .badge("C++", color: 0x00599C))
    }

    @Test func wholeNamesComeBeforeExtensions() {
        #expect(FileLook.of("Makefile") == FileLook.of("rules.mk"))
        #expect(FileLook.of("Dockerfile.dev") == FileLook.of(".dockerignore"))
        #expect(FileLook.of("go.mod") != FileLook.of("main.go"))
        #expect(FileLook.of("package.json") != FileLook.of("data.json"))
        #expect(FileLook.of("README.md") != FileLook.of("notes.md"))
        #expect(FileLook.of(".env.local") == FileLook.of(".env"))
        #expect(FileLook.of("pnpm-lock.yaml") == FileLook.of("yarn.lock"))
    }

    @Test func unknownFilesArePlainDocuments() {
        #expect(FileLook.of("data.bin") == .symbol("doc", color: nil))
        #expect(FileLook.of("NOEXT") == .symbol("doc", color: nil))
    }
}
