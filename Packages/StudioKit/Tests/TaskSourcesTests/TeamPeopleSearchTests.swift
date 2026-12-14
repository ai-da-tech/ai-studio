import Store
import Testing
@testable import TaskSources

@Suite struct TeamPeopleSearchTests {
    let smirnov = TeamMember(id: "1", name: "Андрей Смирнов", email: "a.smirnov@acme.com")

    @Test func latinFindsCyrillic() {
        #expect(JiraTeam.person(smirnov, matches: "smirnov"))
        #expect(JiraTeam.person(smirnov, matches: "Смирн"))
        #expect(JiraTeam.person(smirnov, matches: "андрей"))
    }

    @Test func anyPartOfTheEmail() {
        #expect(JiraTeam.person(smirnov, matches: "acme"))
        #expect(!JiraTeam.person(smirnov, matches: "petrov"))
    }
}
