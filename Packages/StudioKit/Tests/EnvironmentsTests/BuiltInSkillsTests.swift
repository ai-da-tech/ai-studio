import Foundation
import Testing
@testable import Environments

@Suite struct BuiltInSkillsTests {
    @Test func eachHasANameADescriptionAndInstructions() {
        let skills = BuiltInSkills.all
        #expect(skills.count == BuiltInSkills.texts.count)
        #expect(Set(skills.map(\.name)).count == skills.count)
        for skill in skills {
            #expect(skill.isBuiltIn && skill.origin == "AI Studio")
            #expect(skill.name.allSatisfy { $0.isLowercase || $0 == "-" })
            #expect(skill.description.contains("Use when"))
            #expect((skill.content ?? "").count > 200 && !(skill.content ?? "").hasPrefix("---"))
        }
        #expect(BuiltInSkills.enabled(disabled: ["debugging"]).map(\.name).contains("debugging") == false)
    }

    @Test func useSkillLoadsABuiltInOneAndYoursReplacesIt() async throws {
        let mine = Skill(name: "debugging", description: "Mine", path: "/nowhere/SKILL.md", host: LocalHost(), origin: "~/.claude/skills")
        let book = SkillBook([mine] + BuiltInSkills.all)
        #expect(book.skills.first { $0.name == "debugging" }?.isBuiltIn == false)
        let use = try #require(book.tools.first)
        let result = try await use.call(.object(["name": .string("code-review")]))
        #expect(!result.isError && result.content.contains("built into AI Studio") && result.content.contains("file and line"))
    }
}
