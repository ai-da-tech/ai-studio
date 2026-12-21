import AgentKit
import Environments
import Store
import StudioArt
import SwiftUI

/// Edit Project → Skills: each role's skills in this project — every shared skill, only the picked ones or none —
/// and skills of its own, kept in AI Studio. A skill of its own replaces a shared one of the same name for that role.
struct RoleSkillsSection: View {
    @Bindable var draft: ProjectDraft
    let project: Project
    @State private var role = ""
    @State private var shared: [Skill]?
    @State private var editing: OwnSkill?

    /// The project's roles in the order they are listed elsewhere, and any other that has skills set here.
    private var roles: [String] {
        ProjectRoles.handles(team: draft.team, agentIDs: draft.agentIDs, extra: draft.roleSkills.keys)
    }

    private func settings(_ role: String) -> Binding<RoleSkills> {
        Binding(get: { draft.roleSkills[role] ?? RoleSkills() }, set: { draft.roleSkills[role] = $0 })
    }

    var body: some View {
        let roles = roles
        let shown = roles.contains(role) ? role : (roles.first ?? role)
        let settings = settings(shown)
        Section {
            Picker("Role", selection: Binding(get: { shown }, set: { role = $0 })) {
                ForEach(roles, id: \.self) { role in
                    Text(verbatim: "@\(role)" + (draft.roleSkills[role]?.isOverridden == true ? " ●" : "")).tag(role)
                }
            }
            Picker("Shared skills", selection: settings.shared) {
                Text("All").tag(RoleSkills.Shared.all)
                Text("Only the Picked").tag(RoleSkills.Shared.picked)
                Text("None").tag(RoleSkills.Shared.none)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Skills for Each Role")
        } footer: {
            Text("Shared skills are this Mac’s (~/.claude/skills, AI Studio’s folder), the repositories’ (.claude/skills, .ai-studio/skills) and AI Studio’s own. ● marks the roles set here. Claude Code and Codex get the role’s skills through AI Studio’s use_skill and are told to leave their others alone. Agents → Library shows which roles of every project have a skill.")
        }
        if settings.wrappedValue.shared == .picked {
            Section("Shared Skills @\(shown) Has") {
                if let shared {
                    if shared.isEmpty {
                        Text("No shared skills found.").foregroundStyle(.secondary)
                    }
                    ForEach(shared, id: \.name) { skill in
                        sharedRow(skill, settings: settings)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for skills…").foregroundStyle(.secondary)
                    }
                }
            }
        }
        Section {
            ForEach(settings.wrappedValue.own) { skill in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: skill.name.isEmpty ? "…" : skill.name).font(.code().weight(.semibold))
                        if !skill.description.isEmpty {
                            Text(verbatim: skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if shared?.contains(where: { $0.name.caseInsensitiveCompare(skill.name) == .orderedSame }) == true {
                            Text("Replaces the shared skill of this name for @\(shown).").font(.caption).foregroundStyle(StudioColor.accent)
                        }
                    }
                    Spacer()
                    Button { editing = skill } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help("Edit")
                    Button { settings.wrappedValue.own.removeAll { $0.id == skill.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove this skill")
                }
            }
            Button {
                editing = OwnSkill(name: "", description: "", instructions: "")
            } label: {
                Label("Add a Skill for @\(shown)…", systemImage: "plus")
            }
        } header: {
            Text("@\(shown)’s Own Skills")
        } footer: {
            Text("Kept in AI Studio with the project, not in the repository; only @\(shown) gets them.")
        }
        // What this role is offered: the repositories', the linked packs' for it, this Mac's and AI Studio's for it.
        .task(id: "\(project.id) \(shown) \(draft.packs)") {
            let folders = ProjectHosts.folders(of: project)
            let packs = PackLibrary.shared.linked(draft.packs)
            let roles = Set(AgentProfile.builtIn.map(\.id))
            let team = Packs.skills(for: shown, packs: packs.filter { $0.layer != .base }, builtInRoles: roles)
            let base = Packs.skills(for: shown, packs: packs.filter { $0.layer == .base }, builtInRoles: roles)
            shared = SkillBook(await Skills.inProject(folders, on: ProjectHosts.host(for: project)) + team + Skills.mine() + base).skills
        }
        #if DEBUG
        // `-StudioSheet ownSkill` (with `-StudioEditSkills YES`) opens the role's first own skill, for screenshots.
        .onAppear {
            if DebugSheet.wants("ownSkill") { editing = settings.wrappedValue.own.first ?? OwnSkill(name: "", description: "", instructions: "") }
        }
        #endif
        .sheet(item: $editing) { skill in
            OwnSkillSheet(skill: skill, role: shown) { saved in
                editing = nil
                guard var saved else { return }
                saved.learnedPaths = nil
                var current = settings.wrappedValue
                if let index = current.own.firstIndex(where: { $0.id == saved.id }) { current.own[index] = saved } else { current.own.append(saved) }
                settings.wrappedValue = current
            }
        }
    }

    private func sharedRow(_ skill: Skill, settings: Binding<RoleSkills>) -> some View {
        let replaced = settings.wrappedValue.own.contains { $0.name.caseInsensitiveCompare(skill.name) == .orderedSame }
        let isOn = settings.wrappedValue.picked.contains { $0.caseInsensitiveCompare(skill.name) == .orderedSame }
        return Toggle(isOn: Binding(get: { isOn && !replaced }, set: { on in
            var current = settings.wrappedValue
            current.picked.removeAll { $0.caseInsensitiveCompare(skill.name) == .orderedSame }
            if on { current.picked.append(skill.name) }
            settings.wrappedValue = current
        })) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: skill.name).font(.code())
                    Text(verbatim: skill.origin).font(.caption).foregroundStyle(.tertiary)
                }
                if replaced {
                    Text("Replaced by the role’s own skill.").font(.caption).foregroundStyle(StudioColor.accent)
                } else if !skill.description.isEmpty {
                    Text(verbatim: skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .disabled(replaced)
    }
}

/// A project's roles, as Edit Project lists them for their rules and skills: the team's members, or the built-in
/// agents the project picked; then any other with something set for it.
@MainActor
enum ProjectRoles {
    static func handles(team: [ProjectAgent], agentIDs: some Collection<String>, extra: some Sequence<String>) -> [String] {
        let listed = team.isEmpty ? StudioAgents.own.map(\.id).filter { agentIDs.contains($0) } : team.map(\.handle)
        return listed + extra.filter { !listed.contains($0) }.sorted()
    }

    static func handles(of project: Project) -> [String] {
        handles(team: project.team, agentIDs: project.agentIDs, extra: project.roleSkills.keys)
    }
}

/// A role's own skill: its name, when to use it, and the instructions `use_skill` gives.
private struct OwnSkillSheet: View {
    @State var skill: OwnSkill
    let role: String
    let finish: (OwnSkill?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Skill for @\(role)", subtitle: "Only this role gets it, in this project; a shared skill of the same name is replaced for it")
            Divider()
            Form {
                TextField("Name", text: $skill.name, prompt: Text(verbatim: "ansible-deploy"))
                TextField("When to use it", text: $skill.description, prompt: Text("Rolling a change out to stage or production with Ansible"), axis: .vertical)
                    .lineLimit(1...3)
                Section("Instructions") {
                    TextEditor(text: $skill.instructions)
                        .font(.code())
                        .frame(minHeight: 220)
                        .scrollContentBackground(.hidden)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    skill.name = skill.name.trimmingCharacters(in: .whitespaces)
                    finish(skill)
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(skill.name.trimmingCharacters(in: .whitespaces).isEmpty || skill.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 600, height: 560)
    }
}
