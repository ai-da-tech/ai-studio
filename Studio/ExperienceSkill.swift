import Store
import SwiftUI

struct ExperienceSkill: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    let answer: String
    @Environment(\.dismiss) private var dismiss
    @State private var role = ""
    @State private var name = ""
    @State private var purpose = ""
    @State private var instructions = ""
    @State private var reviewed = false
    @State private var failed = false

    private var existing: OwnSkill? {
        workspace.project.roleSkills[role]?.own.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Agent", selection: $role) {
                ForEach(workspace.agents, id: \.id) { Text(verbatim: "@" + $0.id).tag($0.id) }
            }
            HStack {
                TextField("Skill name", text: $name)
                Menu("Update skill") {
                    ForEach(workspace.project.roleSkills[role]?.own ?? []) { skill in
                        Button(skill.name) {
                            name = skill.name
                            purpose = skill.description
                            instructions = skill.instructions + "\n\n" + draft
                        }
                    }
                }
            }
            TextField("When to use", text: $purpose)
            if let existing {
                DisclosureGroup("Current instructions") {
                    ScrollView { Text(verbatim: existing.instructions).textSelection(.enabled) }.frame(maxHeight: 100)
                }
            }
            TextEditor(text: $instructions).border(.quaternary)
            Toggle("I checked the instructions and removed secrets and task-specific commands.", isOn: $reviewed)
            if failed { Text("Could not save skill").foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(existing == nil ? "Create skill" : "Update skill") {
                    let skill = OwnSkill(id: existing?.id ?? UUID(), name: name, description: purpose, instructions: instructions)
                    workspace.changeProject { project in
                        var settings = project.roleSkills[role] ?? RoleSkills()
                        settings.own.removeAll { $0.id == skill.id }
                        settings.own.append(skill)
                        project.roleSkills[role] = settings
                    }
                    failed = workspace.project.roleSkills[role]?.own.contains(skill) != true
                    if !failed {
                        for session in workspace.sessions.values { session.loadedSkills = nil }
                        dismiss()
                    }
                }
                .disabled(!reviewed || role.isEmpty || name.range(of: #"^[a-z0-9]+(-[a-z0-9]+)*$"#, options: .regularExpression) == nil ||
                          name.count > 64 || [purpose, instructions].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
        }
        .padding().frame(width: 620, height: 520)
        .onAppear {
            role = workspace.agents.first(where: { $0.id == task.assignee })?.id ?? workspace.agents.first?.id ?? ""
            name = "task-" + task.id.uuidString.prefix(8).lowercased()
            purpose = task.title
            instructions = draft
        }
        .onChange(of: [role, name, purpose, instructions]) { reviewed = false }
    }

    private var draft: String {
        let tools = (workspace.entries[task.id] ?? []).flatMap { entry -> [String] in
            guard case .turn(_, _, _, let steps, nil, _) = entry.kind else { return [] }
            return steps.compactMap { $0.split(separator: " ").first.map(String.init) }
        }
        return String(localized: "Tools used") + "\n" + Set(tools).sorted().joined(separator: ", ") + "\n\n" + answer.prefix(4000)
    }
}
