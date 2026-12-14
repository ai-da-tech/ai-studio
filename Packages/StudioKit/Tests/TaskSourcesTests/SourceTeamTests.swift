import Foundation
import Store
import Testing
@testable import TaskSources

private struct Items: ItemReader {
    let items: [SourceItem]
    func open() async throws -> [SourceItem] { items }
    func current(_ reference: String) async throws -> SourceItem? { items.first { $0.reference == reference } }
}

@Suite struct SourceTeamTests {
    let ann = TeamMember(id: "ann", name: "Анна Петрова")
    let bob = TeamMember(id: "bob", name: "Bob")

    var team: SourceTeam {
        SourceTeam(trackerName: "GitLab", reader: Items(items: [
            SourceItem(reference: "base/app#1", title: "One", details: "", url: "https://g/1", isOpen: true, state: "Doing", phase: .inProgress, assignee: ann),
            SourceItem(reference: "base/app#2", title: "Two", details: "", url: "https://g/2", isOpen: true, assignee: bob),
            SourceItem(reference: "base/app#3", title: "Three", details: "", url: "https://g/3", isOpen: true),
            SourceItem(reference: "other/lib#4", title: "Four", details: "", url: "https://g/4", isOpen: true),
            SourceItem(reference: "base/app#5", title: "Five", details: "", url: "https://g/5", isOpen: true, assignee: ann),
        ]), writer: nil)
    }

    @Test func theTeamsPeopleAndTheProjectsUnassignedIssues() async throws {
        let issues = try await team.issues(of: PeopleTeam(name: "Dev", members: [ann], projects: ["BASE/APP"]))
        #expect(issues.map(\.key) == ["base/app#1", "base/app#3", "base/app#5"])
        #expect(issues[0].phase == .inProgress && issues[0].status == "Doing" && issues[0].project == "base/app")
        #expect(issues[1].status == "Open" && issues[1].phase == .toDo)
    }

    @Test func recentPeopleMostFirstAndFoundInEitherAlphabet() async throws {
        #expect(try await team.recentPeople(in: []).map(\.id) == ["ann", "bob"])
        #expect(try await team.people(matching: "petrova", projects: [], known: []).map(\.id) == ["ann"])
    }

    @Test func projectsOfReferences() {
        #expect(SourceTeam.project(of: "group/app#12") == "group/app")
        #expect(SourceTeam.project(of: "group/app!7") == "group/app")
        #expect(SourceTeam.project(of: "OPS-12") == "OPS")
    }
}
