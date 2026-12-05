import AppKit
import Environments
import SwiftUI

/// Settings → Skills: the skills agents have on this Mac — Claude Code's and AI Studio's own — and the folder for
/// new ones. A project's repositories add theirs (`.claude/skills`, `.ai-studio/skills`) in its tasks.
struct SkillsSettings: View {
    @State private var skills: [Skill]?

    var body: some View {
        Form {
            Section {
                if let skills {
                    if skills.isEmpty {
                        Text("No skills yet.").foregroundStyle(.secondary)
                    }
                    ForEach(skills, id: \.path) { skill in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: skill.name).font(.body.weight(.medium))
                            if !skill.description.isEmpty {
                                Text(verbatim: skill.description).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Text(verbatim: skill.origin).font(.caption.monospaced()).foregroundStyle(.tertiary)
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
    }

    private func load() async {
        skills = await Skills.onMac().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
