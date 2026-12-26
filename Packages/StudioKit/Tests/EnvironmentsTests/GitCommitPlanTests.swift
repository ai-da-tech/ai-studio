import Testing
@testable import Environments

@Suite struct GitCommitPlanTests {
    @Test(arguments: [false, true])
    func emptySelectionCannotCommit(amend: Bool) {
        let file = ChangedFile(path: "a", oldPath: nil, kind: .modified, isStaged: true)
        let key = GitCommitPlan.Key(root: "one", path: "a")
        let plan = GitCommitPlan(roots: ["one"], files: ["one": [file]], included: [], partial: [key: []],
                                 patches: [:], message: "subject", amend: amend, amendTarget: "one")
        #expect(plan == nil)
    }

    @Test func selectionIsRootScopedAndAmendCannotCrossRepositories() throws {
        let file = ChangedFile(path: "a", oldPath: nil, kind: .modified, isStaged: false)
        let key = GitCommitPlan.Key(root: "two", path: "a")
        func plan(amend: String? = nil, hunks: Set<Int> = []) -> GitCommitPlan? {
            GitCommitPlan(roots: ["one", "two"], files: ["one": [file], "two": [file]],
                          included: hunks.isEmpty ? [key] : [], partial: [key: hunks], patches: [:],
                          message: "subject", amend: amend != nil, amendTarget: amend)
        }
        #expect(plan()?.steps.map(\.root) == ["two"])
        #expect(plan(amend: "one") == nil)
        #expect(plan(amend: "two")?.steps.first?.parts.first?.file == file)
        #expect(plan(hunks: [42]) == nil)
    }
}
