import Foundation
import Store
import Testing
@testable import Environments

@Suite struct PacksTests {
    /// A pack folder written for the test, removed after.
    private func withPack(_ files: [String: String], _ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "packs-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = root.appending(path: "acme", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, text) in files {
            let file = folder.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        try body(root)
    }

    @Test func readsAPackFolder() throws {
        try withPack([
            "pack.md": "---\nname: Acme\ndescription: How Acme works\n---\nLonger text.",
            "rules.md": "---\nbranch: feat/{key}\n---\nRun the linter.\n<!-- agent: review -->\nBlock on missing tests.",
            "roles/review.md": "Check migrations twice.",
            "roles/@devops.md": "---\nx: y\n---\nNever touch prod.",
            "skills/deploy/SKILL.md": "---\nname: deploy\ndescription: Ship it\nroles: [devops, lead]\n---\nSteps.",
            "skills/style/SKILL.md": "---\nname: style\ndescription: Acme style\n---\nTabs.",
            "skills/empty/README.md": "not a skill",
        ]) { root in
            let packs = Packs.installed(in: root)
            #expect(packs.count == 1)
            let pack = try #require(packs.first)
            #expect(pack.id == "acme")
            #expect(pack.name == "Acme")
            #expect(pack.summary == "How Acme works")
            #expect(pack.layer == .team)
            #expect(pack.rules.branch == "feat/{key}")
            #expect(pack.rules.notes == "Run the linter.")
            #expect(pack.rules.agents["review"] == "Block on missing tests.\n\nCheck migrations twice.")
            #expect(pack.rules.agents["devops"] == "Never touch prod.")
            #expect(pack.skills.map(\.name) == ["deploy", "style"])
            #expect(pack.skills(for: "devops").map(\.name) == ["deploy", "style"])
            #expect(pack.skills(for: "dev").map(\.name) == ["style"])
        }
    }

    @Test func aFolderWithoutPackFilesIsNoPack() throws {
        try withPack(["notes.txt": "hello"]) { root in
            #expect(Packs.installed(in: root).isEmpty)
        }
        #expect(Packs.installed(in: URL(filePath: "/nonexistent-\(UUID())")).isEmpty)
    }

    @Test func rolesAreReadInEveryWay() {
        #expect(Packs.list("dev, review") == ["dev", "review"])
        #expect(Packs.list("[dev, \"review\"]") == ["dev", "review"])
        #expect(Packs.list("@dev @lead") == ["dev", "lead"])
        #expect(Packs.list(nil).isEmpty)
        #expect(PackSkill(name: "a", description: "", roles: ["all"]).isFor("anyone"))
        #expect(PackSkill(name: "a", description: "", roles: ["Dev"]).isFor("dev"))
    }

    private func pack(_ name: String, _ rules: ProjectRules, skills: [PackSkill] = [], layer: Pack.Layer = .team) -> Pack {
        Pack(id: name.lowercased(), name: name, summary: "", layer: layer, folder: nil, rules: rules, skills: skills)
    }

    @Test func theProjectsRulesWinAndEachPackIsNamed() {
        let acme = pack("Acme", ProjectRules(branch: "feat/{key}", commit: "{type}: {summary}", notes: "Lint.", agents: ["review": "Tests first."]))
        let infra = pack("Infra", ProjectRules(branch: "ops/{key}", notes: "Terraform only.", agents: ["devops": "No prod."]))
        let own = ProjectRules(commit: "{key} {summary}", notes: "Ours.", agents: ["review": "Be kind."])
        let merged = Packs.rules(own, packs: [acme, infra])
        #expect(merged.branch == "feat/{key}")
        #expect(merged.commit == "{key} {summary}")
        #expect(merged.notes == "From the pack Acme:\nLint.\n\nFrom the pack Infra:\nTerraform only.\n\nThe project's own:\nOurs.")
        #expect(merged.agents["review"] == "From the pack Acme:\nTests first.\n\nThe project's own:\nBe kind.")
        #expect(merged.agents["devops"] == "From the pack Infra:\nNo prod.")
        #expect(Packs.rules(own, packs: []) == own)
        #expect(Packs.rules(own, packs: [pack("Empty", ProjectRules())]) == own)
    }

    @Test func skillsGoToTheirRolesTheLaterLayerFirst() {
        let base = pack("AI Studio", ProjectRules(), skills: [
            PackSkill(name: "committing", description: "", roles: ["dev"], content: "base"),
            PackSkill(name: "planning", description: "", roles: ["lead"], content: "plan"),
        ], layer: .base)
        let team = pack("Acme", ProjectRules(), skills: [
            PackSkill(name: "committing", description: "Acme's", roles: [], path: "/acme/committing/SKILL.md"),
            PackSkill(name: "deploy", description: "", roles: ["devops"], path: "/acme/deploy/SKILL.md"),
        ])
        let known: Set<String> = ["dev", "lead", "devops"]
        let dev = Packs.skills(for: "dev", packs: [base, team], builtInRoles: known)
        #expect(dev.map(\.name) == ["committing", "committing"])
        #expect(dev.first?.origin == "pack Acme")
        // The book keeps the first of a name: the team's.
        #expect(SkillBook(dev).skills.map(\.origin) == ["pack Acme"])
        #expect(Packs.skills(for: "devops", packs: [base, team], builtInRoles: known).map(\.name) == ["committing", "deploy"])
        // A team's own role, unknown to AI Studio, has all of the base pack.
        #expect(Packs.skills(for: "backend", packs: [base], builtInRoles: known).map(\.name) == ["committing", "planning"])
    }

    @Test func theBasePackTargetsBuiltInSkills() {
        let base = Packs.base(disabled: [])
        #expect(base.layer == .base)
        #expect(base.skills.count == BuiltInSkills.all.count)
        #expect(base.skills(for: "review").contains { $0.name == "code-review" })
        #expect(!base.skills(for: "designer").contains { $0.name == "committing" })
        // writing-skills is for everyone.
        #expect(base.skills(for: "designer").contains { $0.name == "writing-skills" })
        #expect(!Packs.base(disabled: ["planning"]).skills.contains { $0.name == "planning" })
    }
}
