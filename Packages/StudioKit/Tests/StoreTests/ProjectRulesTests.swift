import Foundation
import Testing
import Secrets
@testable import Store

@Suite struct ProjectRulesTests {
    let id = UUID(uuidString: "ABCDEF12-0000-4000-8000-000000000000")!

    @Test func aBranchIsNamedAfterTheTrackersKey() {
        let rules = ProjectRules(branch: "feat/{key}", commit: "feat : {key}")
        #expect(rules.branch(key: "SHN-6476", title: "Бэк. Профиль сотрудника", id: id) == "feat/SHN-6476")
        #expect(rules.commitSubject(key: "SHN-6476", title: "", id: id) == "feat : SHN-6476")
        // GitHub's `#12` is its number.
        #expect(rules.branch(key: "#12", title: "", id: id) == "feat/12")
        // A task of the user's own has no key: the branch is left to the agent.
        #expect(rules.branch(key: nil, title: "Slow search", id: id) == nil)
        #expect(rules.briefing(key: nil, title: "Slow search", id: id) == nil)
    }

    @Test func titlesAndIDsFillTheirPlaces() {
        let rules = ProjectRules(branch: "ai/{id}-{slug}")
        #expect(rules.branch(key: nil, title: "Fix: the login page!", id: id) == "ai/abcdef12-fix-the-login-page")
        // A title of no ASCII words leaves no dangling dash.
        #expect(rules.branch(key: nil, title: "Профиль", id: id) == "ai/abcdef12")
    }

    @Test func theAgentIsToldTheBranchTheCommitAndTheNotes() throws {
        let rules = ProjectRules(branch: "feat/{key}", commit: "feat : {key}", notes: "Run go test ./... before committing.")
        let text = try #require(rules.briefing(key: "SHN-6476", title: "", id: id))
        #expect(text.contains("Work on the branch feat/SHN-6476"))
        #expect(text.contains("git switch feat/SHN-6476"))
        #expect(text.contains("Commit subjects: feat : SHN-6476 {summary}"))
        #expect(text.hasSuffix("Run go test ./... before committing."))
    }

    @Test func projectsSavedBeforeRulesReadAsEmpty() throws {
        let rules = try JSONDecoder().decode(ProjectRules.self, from: Data("{}".utf8))
        #expect(rules.isEmpty)
        let partial = try JSONDecoder().decode(ProjectRules.self, from: Data(#"{"branch":"feat/{key}"}"#.utf8))
        #expect(partial == ProjectRules(branch: "feat/{key}"))
    }

    @Test func theAgentPicksTheKindOfChange() throws {
        let rules = ProjectRules(branch: "{type}/{key}", commit: "{type}: {key}")
        #expect(rules.branch(key: "SHN-6476", title: "", id: id) == "{type}/SHN-6476")
        #expect(rules.branch(key: "SHN-6476", title: "", id: id, type: "fix") == "fix/SHN-6476")
        let text = try #require(rules.briefing(key: "SHN-6476", title: "", id: id))
        #expect(text.contains("{type} below is the kind of change"))
    }

    @Test func rulesGoToMarkdownAndBack() {
        let markdown = """
        ---
        branch: "{type}/{key}"
        commit: {type}: {key}
        ---

        Допускаются следующие commit'ы:

        feat: Новый функционал
        fix: Исправление бага
        """
        let rules = ProjectRules(markdown: markdown)
        #expect(rules.branch == "{type}/{key}" && rules.commit == "{type}: {key}")
        #expect(rules.notes.hasPrefix("Допускаются") && rules.notes.hasSuffix("fix: Исправление бага"))
        #expect(ProjectRules(markdown: rules.markdown) == rules)
        // A file without front matter is all notes.
        #expect(ProjectRules(markdown: "Run the tests.\n") == ProjectRules(notes: "Run the tests."))
    }

    @Test func templatesAreMarkdownFilesInAFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ProjectRulesTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        try ProjectRulesTemplate.save(ProjectRules(branch: "feat/{key}"), named: "lime", in: folder)
        try ProjectRulesTemplate.save(ProjectRules(branch: "fix/{key}", notes: "Tests first."), named: "lime", in: folder)
        try "not rules".write(to: folder.appending(path: "readme.txt"), atomically: true, encoding: .utf8)
        let saved = ProjectRulesTemplate.saved(in: folder)
        #expect(saved.map(\.name) == ["lime"])
        #expect(saved.first?.rules == ProjectRules(branch: "fix/{key}", notes: "Tests first."))
    }

    @Test func aProjectKeepsItsRules() throws {
        let database = try StudioDatabase(vault: MemoryVault())
        var project = Project(name: "lime", repositories: [], environment: .local)
        project.rules = ProjectRules(branch: "feat/{key}", commit: "feat : {key}")
        _ = try database.projects.add(project)
        #expect(try database.projects.all().first?.rules == project.rules)
    }

    @Test func theCommitSaysWhatWasDone() {
        let rules = ProjectRules(branch: "{type}/{key}", commit: "{type}: {key} {summary}")
        #expect(rules.commitSubject(key: "SHN-6476", title: "", id: id, type: "feat", summary: "профиль сотрудника") == "feat: SHN-6476 профиль сотрудника")
        // A template without the place gets what was done after it.
        let short = ProjectRules(commit: "{type}: {key}")
        #expect(short.commitSubject(key: "SHN-6476", title: "", id: id, type: "fix", summary: "пустой профиль") == "fix: SHN-6476 пустой профиль")
        // The agent is told to write it, whichever the template.
        for rules in [rules, short] {
            #expect(rules.briefing(key: "SHN-6476", title: "", id: id)?.contains("Commit subjects: {type}: SHN-6476 {summary} — {summary} being what the commit does") == true)
        }
    }
}
