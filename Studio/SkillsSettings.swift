import AppKit
import Environments
import SwiftUI

/// Settings → Skills: the skills agents have on this Mac — Claude Code's and AI Studio's own — and the folder for
/// new ones. A project's repositories add theirs (`.claude/skills`, `.ai-studio/skills`) in its tasks.
struct SkillsSettings: View {
    @State private var skills: [Skill]?
    @State private var disabled = BuiltInSkills.disabled
    @State private var shown: BuiltInSkill?

    var body: some View {
        Form {
            Section {
                if let skills {
                    if !skills.contains(where: { !$0.isBuiltIn }) {
                        Text("No skills yet.").foregroundStyle(.secondary)
                    }
                    ForEach(skills.filter { !$0.isBuiltIn }, id: \.path) { skill in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: skill.name).font(.body.weight(.medium))
                            if !skill.description.isEmpty {
                                Text(verbatim: skill.description).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Text(verbatim: skill.origin).font(.code(-2)).foregroundStyle(.tertiary)
                        }
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: skill.path)]) }
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } header: {
                Text("On this Mac")
            } footer: {
                Text("A skill is a folder with a SKILL.md: a name and when to use it at the top, the instructions below — the format Claude Code uses. Agents see the list and load a skill when the work matches it. A project’s repositories add theirs in .claude/skills or .ai-studio/skills.")
            }
            Section {
                ForEach(BuiltInSkills.all, id: \.name) { skill in
                    Toggle(isOn: Binding(get: { !disabled.contains(skill.name) }, set: { on in
                        if on { disabled.remove(skill.name) } else { disabled.insert(skill.name) }
                        UserDefaults.standard.set(disabled.sorted(), forKey: BuiltInSkills.disabledKey)
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: skill.name).font(.body.weight(.medium))
                                if overridden.contains(skill.name) {
                                    Text("replaced by yours").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(verbatim: skill.description).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                    .contextMenu {
                        Button("Show Instructions") { shown = BuiltInSkill(skill: skill) }
                    }
                }
            } header: {
                Text("Built into AI Studio")
            } footer: {
                Text("Written after Anthropic’s guidance for agents. A skill of yours or a project’s with the same name replaces one of these.")
            }
            Section {
                HStack {
                    Button("Open Skills Folder") {
                        try? FileManager.default.createDirectory(at: Skills.studioFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Skills.studioFolder)
                    }
                    Button("Reload") { Task { await load() } }
                }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        #if DEBUG
        // `-StudioSheet builtInSkill` shows the first built-in skill's instructions, for screenshots.
        .onAppear { if DebugSheet.wants("builtInSkill") { shown = BuiltInSkills.all.first.map(BuiltInSkill.init) } }
        #endif
        .sheet(item: $shown) { shown in
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: shown.skill.name).font(.headline)
                ScrollView {
                    Text(verbatim: shown.skill.content ?? "")
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Done") { self.shown = nil }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(18)
            .frame(width: 560, height: 460)
        }
    }

    /// Built-in skills a skill of the user's of the same name replaces.
    private var overridden: Set<String> {
        Set((skills ?? []).filter { !$0.isBuiltIn }.map(\.name))
    }

    private struct BuiltInSkill: Identifiable {
        let skill: Skill
        var id: String { skill.name }
    }

    private func load() async {
        skills = await Skills.onMac().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
