import Store
import Testing

@Test func taskAssignmentRespectsProjectRoles() {
    let roles = ["dev", "architect", "lead", "custom"]
    #expect(ProjectTask.initialAgent(available: roles, coordinator: nil) == "lead")
    #expect(ProjectTask.initialAgent(available: roles, coordinator: "custom") == "custom")
    #expect(ProjectTask.initialAgent(available: roles, coordinator: "custom", assigned: "dev") == "dev")
    #expect(ProjectTask.initialAgent(available: ["dev", "architect"], coordinator: "gone") == "architect")
    #expect(ProjectTask.initialAgent(available: ["review", "dev"], coordinator: nil) == "dev")
    #expect(ProjectTask.initialAgent(available: ["review", "qa"], coordinator: nil) == "review")
    #expect(ProjectTask.initialAgent(available: [], coordinator: nil) == nil)
}
