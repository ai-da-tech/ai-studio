import AgentKit
import Foundation
import Testing
@testable import Environments

@Suite struct SkillsTests {
    @Test func frontMatterGivesNameAndDescription() {
        let plain = Skills.parse("---\nname: pdf\ndescription: \"Read, merge and split PDFs\"\n---\n\n# PDF\nUse pypdf.")
        #expect(plain.name == "pdf" && plain.description == "Read, merge and split PDFs" && plain.body == "# PDF\nUse pypdf.")
        let folded = Skills.parse("---\nname: deploy\ndescription: >\n  Deploys the app\n  to staging.\nallowed-tools: Bash\n---\nSteps")
        #expect(folded.description == "Deploys the app to staging." && folded.body == "Steps")
        #expect(Skills.parse("# No front matter").name == nil)
    }

    @Test func skillsAreFoundInTheirFoldersAndLoaded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "skills-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        for (folder, text) in [("release", "---\nname: release\ndescription: Cuts a release\n---\nTag it, then push the tag."),
                               ("Notes", "Just text, no front matter.")] {
            let dir = root.appending(path: ".claude/skills/\(folder)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        }
        let skills = await Skills.inProject([root.path(percentEncoded: false)], on: LocalHost())
        #expect(Set(skills.map(\.name)) == ["release", "Notes"])
        let book = SkillBook(skills + skills)
        #expect(book.skills.count == 2)
        #expect(book.prompt()?.contains("- release: Cuts a release") == true)
        let loaded = try await book.tools[0].call(.object(["name": .string("Release")]))
        #expect(!loaded.isError && loaded.content.hasSuffix("Tag it, then push the tag."))
        #expect(try await book.tools[0].call(JSONValue.object(["name": .string("nope")])).isError)
        #expect(SkillBook([]).tools.isEmpty && SkillBook([]).prompt() == nil)
    }
}
