import AppKit
import Environments
import Store
import StudioArt
import SwiftUI

/// Library → Skills: the skills agents have on this Mac — Claude Code's and AI Studio's own, and the
/// built-in ones — and, for the one picked, which roles of each project have it, given or taken in place. It was
/// Settings → Skills, which listed them but couldn't give one to a role (the user, 2026-12-13). A project's
/// repositories add theirs (`.claude/skills`, `.ai-studio/skills`) in its tasks; Edit Project → Skills sets a role's
/// own.
struct SkillsLibrary: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var skills: [Skill]?
    @State private var disabled = BuiltInSkills.disabled
    @State private var picked: String?

    /// The user's skills on this Mac; the built-in ones are listed apart.
    private var mine: [Skill] { (skills ?? []).filter { !$0.isBuiltIn } }

    private static func id(_ skill: Skill) -> String { (skill.isBuiltIn ? "built-in:" : "mac:") + skill.name }

    private var shown: Skill? {
        let all = mine + BuiltInSkills.all
        return all.first { Self.id($0) == picked } ?? all.first
    }

    var body: some View {
        // A skill is text to read, as rules are: the list is a column on the left and the chosen skill takes the page,
        // its instructions on it — they were behind a button in a 320-point panel (the check of 2026-12-14).
        RememberedSplit(storageKey: "LibraryList", minLeading: 340, minTrailing: 360, panel: .resizableLeading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "On this Mac", detail: "A skill is a folder with a SKILL.md: a name and when to use it at the top, the instructions below — the format Claude Code uses. Agents see the list and load a skill when the work matches it. A project’s repositories add theirs in .claude/skills or .ai-studio/skills.")
                        HStack {
                            Button("Open Skills Folder") {
                                try? FileManager.default.createDirectory(at: Skills.studioFolder, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(Skills.studioFolder)
                            }
                            Button("Reload") { Task { await load() } }
                        }
                        if skills == nil {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        } else if mine.isEmpty {
                            note("No skills yet.")
                        } else {
                            AgentList {
                                ForEach(mine, id: \.path) { skill in row(skill) }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "Built into AI Studio", detail: "Written after Anthropic’s guidance for agents. A skill of yours or a project’s with the same name replaces one of these.")
                        AgentList {
                            ForEach(BuiltInSkills.all, id: \.name) { skill in row(skill) }
                        }
                    }
                }
                .padding(16)
            }
        } trailing: {
            if let shown {
                SkillInspector(skill: shown, projects: projects, workspaces: workspaces, disabled: $disabled,
                               isReplaced: shown.isBuiltIn && mine.contains { $0.name == shown.name })
                    .id(Self.id(shown))
                    .frame(maxWidth: .infinity)
            }
        }
        .task { await load() }
    }

    private func row(_ skill: Skill) -> some View {
        let off = skill.isBuiltIn && disabled.contains(skill.name)
        return LibraryRow(symbol: skill.isBuiltIn ? "sparkles" : "book.pages", title: Text(verbatim: skill.name),
                          detail: Text(verbatim: skill.description), trailing: Text(verbatim: skill.isBuiltIn ? "" : skill.origin),
                          isPicked: shown.map(Self.id) == Self.id(skill)) {
            picked = Self.id(skill)
        } badge: {
            if off { LibraryBadge("Off") } else if skill.isBuiltIn, mine.contains(where: { $0.name == skill.name }) { LibraryBadge("Replaced by yours") }
        }
    }

    private func load() async {
        skills = await Skills.onMac().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// A skill's panel: what it is, whether it is on for everyone, and which roles of each project have it.
private struct SkillInspector: View {
    let skill: Skill
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @Binding var disabled: Set<String>
    let isReplaced: Bool
    /// The skill's instructions: a built-in one's own, a folder's SKILL.md.
    @State private var instructions: String?
    /// The project a role is being taken off while its shared skills are looked for.
    @State private var working: Project.ID?

    private var isOff: Bool { skill.isBuiltIn && disabled.contains(skill.name) }

    var body: some View {
        VStack(spacing: 0) {
            LibraryInspectorHead(symbol: skill.isBuiltIn ? "sparkles" : "book.pages", title: Text(verbatim: skill.name),
                                 detail: Text(verbatim: skill.isBuiltIn ? String(localized: "Built into AI Studio") : skill.origin))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section {
                    if !skill.description.isEmpty {
                        Text(verbatim: skill.description).foregroundStyle(.secondary)
                    }
                    if skill.isBuiltIn {
                        Toggle("Offered to agents", isOn: Binding(get: { !disabled.contains(skill.name) }, set: { on in
                            if on { disabled.remove(skill.name) } else { disabled.insert(skill.name) }
                            UserDefaults.standard.set(disabled.sorted(), forKey: BuiltInSkills.disabledKey)
                        }))
                        if isReplaced {
                            Text("A skill of yours of this name replaces it.").font(.caption).foregroundStyle(.secondary)
                        }
                        // AI Studio's pack gives each built-in skill to the roles it helps; a team's own roles have them all.
                        if let roles = Packs.base(disabled: []).skills.first(where: { $0.name == skill.name })?.roles, !roles.isEmpty {
                            LabeledContent("For") {
                                Text(verbatim: roles.filter { $0 != "default" }.map { "@" + $0 }.joined(separator: ", "))
                            }
                        } else {
                            LabeledContent("For") { Text("Every role") }
                        }
                    } else {
                        HStack {
                            Button("Open in Editor") { NSWorkspace.shared.open(URL(filePath: skill.path).appending(path: "SKILL.md")) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: skill.path)]) }
                        }
                    }
                }
                Section("Instructions") {
                    Text(verbatim: instructions ?? "")
                        .font(.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if projects.projects.isEmpty {
                    Section("Projects") {
                        Text("No projects yet. Once there are, each role’s skills are given and taken here.").foregroundStyle(.secondary)
                    }
                }
                ForEach(projects.projects) { project in
                    Section {
                        ForEach(ProjectRoles.handles(of: project), id: \.self) { role in roleToggle(role, in: project) }
                    } header: {
                        HStack(spacing: 6) {
                            Label(project.name, systemImage: project.environment.symbol)
                            if working == project.id { ProgressView().controlSize(.mini) }
                        }
                    }
                }
                if !projects.projects.isEmpty {
                    Section {
                    } footer: {
                        Text("On: the role has it in that project. Taking it from a role that has every shared skill leaves it the others by name; a role’s own skill of this name, set in Edit Project → Skills, replaces it.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isOff)
        }
        .task {
            if let content = skill.content {
                instructions = content
            } else {
                let file = URL(filePath: skill.path).appending(path: "SKILL.md")
                instructions = await Task.detached { try? String(contentsOf: file, encoding: .utf8) }.value
            }
        }
    }

    private func roleToggle(_ role: String, in project: Project) -> some View {
        let settings = project.roleSkills[role] ?? RoleSkills()
        let replaced = settings.own.contains { $0.name.caseInsensitiveCompare(skill.name) == .orderedSame }
        return Toggle(isOn: Binding(get: { settings.gives(shared: skill.name) }, set: { give($0, to: role, in: project) })) {
            HStack(spacing: 8) {
                AgentAvatar(agentID: role, size: 18)
                Text(verbatim: "@\(role)")
                if replaced {
                    Text("its own replaces it").font(.caption).foregroundStyle(.secondary)
                } else if settings.shared != .all {
                    Text(settings.shared == .none ? "no shared skills" : "only picked ones").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
        .disabled(replaced || working == project.id)
    }

    /// Gives the skill to the role or takes it away, through the role's skills as Edit Project → Skills keeps them:
    /// a role with none gets only this one, a role with all of them keeps the others by name.
    private func give(_ on: Bool, to role: String, in project: Project) {
        var settings = project.roleSkills[role] ?? RoleSkills()
        let name = skill.name
        settings.picked.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        if on {
            switch settings.shared {
            case .all: return
            case .picked: settings.picked.append(name)
            case .none:
                settings.shared = .picked
                settings.picked = [name]
            }
            save(settings, for: role, in: project)
        } else {
            switch settings.shared {
            case .none: return
            case .picked: save(settings, for: role, in: project)
            case .all:
                // The project's other shared skills — its repositories' and this Mac's — are named, so the role
                // keeps them; they are looked for where the project is.
                working = project.id
                Task {
                    let found = SkillBook(await Skills.inProject(ProjectHosts.folders(of: project), on: ProjectHosts.host(for: project)) + Skills.onMac()).skills
                    settings.shared = .picked
                    settings.picked = found.map(\.name).filter { $0.caseInsensitiveCompare(name) != .orderedSame }
                    if let current = projects.project(project.id) { save(settings, for: role, in: current) }
                    working = nil
                }
            }
        }
    }

    private func save(_ settings: RoleSkills, for role: String, in project: Project) {
        workspaces.workspace(for: project).changeProject { $0.roleSkills[role] = settings }
    }
}
