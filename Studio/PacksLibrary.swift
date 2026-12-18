import AppKit
import Environments
import Store
import StudioArt
import SwiftUI

/// Library → Packs: rules and skills for every role, kept together and linked to projects rather than copied into
/// them (the user, 2026-12-16). AI Studio's own pack is built in; a team's is a folder in ~/.ai-studio/packs, most
/// often a git repository the company shares, cloned and brought up to date here. A project links the ones it uses
/// in Edit Project → Rules, or here; its own rules and skills come on top.
struct PacksLibrary: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var library = PackLibrary.shared
    @State private var picked: String?
    @State private var adding = false
    @State private var address = ""
    @State private var naming = false
    @State private var name = ""
    @State private var removing: Pack?

    private var all: [Pack] { [library.base] + library.installed }
    /// The one picked, else the first of the list — a team's before AI Studio's own.
    private var shown: Pack? { all.first { $0.id == picked } ?? library.installed.first ?? library.base }

    var body: some View {
        RememberedSplit(storageKey: "LibraryList", minLeading: 340, minTrailing: 360, panel: .resizableLeading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "Your Team’s", detail: "A pack is a folder of rules and skills for every role: rules.md, roles/<role>.md, skills/<name>/SKILL.md. Kept in ~/.ai-studio/packs — clone one your company keeps in git, or make one. Projects link packs, so a change reaches every project that uses it.")
                        HStack {
                            Button("Add from Git…") { address = ""; adding = true }
                            Button("New Pack…") { name = ""; naming = true }
                            Spacer()
                            Button { library.reveal(nil) } label: { Image(systemName: "folder") }
                                .help("Show ~/.ai-studio/packs in Finder")
                                .accessibilityLabel("Show in Finder")
                            Button { library.reload() } label: { Image(systemName: "arrow.clockwise") }
                                .help("Read the packs again")
                                .accessibilityLabel("Reload")
                        }
                        Picker("Update from Git", selection: $library.autoUpdate) {
                            ForEach(PackLibrary.AutoUpdate.allCases) { Text($0.title).tag($0) }
                        }
                        .help("When packs cloned from git are pulled by themselves; Update on a pack pulls it any time. Once a day is checked at launch and every hour.")
                        if let work = library.working[""] {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(verbatim: work).foregroundStyle(.secondary) }
                        }
                        if library.installed.isEmpty {
                            Text("No packs yet.").foregroundStyle(.secondary)
                        } else {
                            AgentList { ForEach(library.installed) { pack in row(pack) } }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "Built into AI Studio", detail: "Every project has it: AI Studio’s skills, each given to the roles it helps. A pack or a project with a skill of the same name replaces it.")
                        AgentList { row(library.base) }
                    }
                }
                .padding(16)
            }
        } trailing: {
            if let shown {
                PackInspector(pack: shown, library: library, projects: projects, workspaces: workspaces) { removing = $0 }
                    .id(shown.id)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity)
        .onAppear { library.reload() }
        .alert("Add a Pack from Git", isPresented: $adding) {
            TextField("Address", text: $address, prompt: Text(verbatim: "git@github.com:acme/ai-pack.git"))
            Button("Clone") { let address = address; Task { await library.install(from: address) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The repository is cloned into ~/.ai-studio/packs with this Mac’s git and its keys; Update pulls it later.")
        }
        .alert("New Pack", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Create") { if let pack = library.create(named: name) { picked = pack.id; library.reveal(pack) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A folder in ~/.ai-studio/packs, opened in Finder to fill.")
        }
        .confirmationDialog(removing.map { String(localized: "Move the pack “\($0.name)” to the Trash?") } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { pack in
            Button("Move to Trash", role: .destructive) { library.remove(pack) }
        } message: { _ in
            Text("Projects linking it go on without it.")
        }
        .alert("Packs", isPresented: Binding(get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: library.problem ?? "")
        }
    }

    private func row(_ pack: Pack) -> some View {
        let users = projects.projects.filter { pack.layer == .base || $0.packs.contains(pack.id) }.count
        return LibraryRow(symbol: pack.layer == .base ? "sparkles" : "shippingbox", title: Text(verbatim: pack.name),
                          detail: Text(verbatim: pack.summary),
                          trailing: Text(pack.layer == .base ? "Every project" : "Projects: \(users)"),
                          isPicked: shown?.id == pack.id) {
            picked = pack.id
        } badge: {
            if pack.remote != nil { LibraryBadge("Git") }
        }
    }
}

/// A pack's panel: what it gives each role, and the projects that link it.
private struct PackInspector: View {
    let pack: Pack
    let library: PackLibrary
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let remove: (Pack) -> Void

    /// The roles its rules speak to, one by one.
    private var roles: [String] { pack.rules.agents.keys.sorted() }

    var body: some View {
        VStack(spacing: 0) {
            LibraryInspectorHead(symbol: pack.layer == .base ? "sparkles" : "shippingbox", title: Text(verbatim: pack.name),
                                 detail: Text(verbatim: pack.remote ?? pack.folder.map { $0.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? String(localized: "Built into AI Studio")))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section {
                    if !pack.summary.isEmpty { Text(verbatim: pack.summary).foregroundStyle(.secondary) }
                    if pack.folder != nil {
                        HStack {
                            if pack.remote != nil {
                                Button("Update") { Task { await library.update(pack) } }
                                    .disabled(library.working[pack.id] != nil)
                                    .help("Pulls the pack’s repository")
                            }
                            Button("Show in Finder") { library.reveal(pack) }
                            Spacer()
                            Button("Move to Trash…", role: .destructive) { remove(pack) }
                        }
                        if let work = library.working[pack.id] {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(verbatim: work).foregroundStyle(.secondary) }
                        } else if let failure = library.failed[pack.id] {
                            Label { Text("Not updated: \(failure)") } icon: { Image(systemName: "exclamationmark.triangle") }
                                .font(.callout)
                                .foregroundStyle(StudioColor.waiting)
                                .textSelection(.enabled)
                        }
                    }
                }
                if pack.layer != .base { projectsSection }
                if !(pack.rules.branch + pack.rules.commit + pack.rules.notes).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section("Rules for Every Role") {
                        if !pack.rules.branch.isEmpty { LabeledContent("Branch") { Text(verbatim: pack.rules.branch).font(.code()) } }
                        if !pack.rules.commit.isEmpty { LabeledContent("Commit message") { Text(verbatim: pack.rules.commit).font(.code()) } }
                        if !pack.rules.notes.isEmpty { prose(pack.rules.notes) }
                    }
                }
                ForEach(roles, id: \.self) { handle in
                    Section {
                        if let rules = pack.rules.agents[handle] { prose(rules) }
                    } header: {
                        Text("Rules for @\(handle)")
                    }
                }
                if !pack.skills.isEmpty {
                    Section {
                        skillList(pack.skills)
                    } header: {
                        Text("Skills")
                    } footer: {
                        if pack.layer == .base { Text("A team’s own roles, whose names AI Studio doesn’t know, get every one of these.") }
                    }
                }
                if pack.rules.isEmpty && pack.skills.isEmpty {
                    Section { Text("Empty: add rules.md, roles/<role>.md or skills/<name>/SKILL.md to its folder.").foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
            // A form that nearly fills the page took its whole height and pushed the window's content up and out of
            // sight, the sidebar's too: it scrolls in the room there is.
            .frame(minHeight: 0, maxHeight: .infinity)
        }
        .frame(minHeight: 0, maxHeight: .infinity)
    }

    private func prose(_ text: String) -> some View {
        Text(verbatim: text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func skillList(_ skills: [PackSkill]) -> some View {
        ForEach(skills, id: \.name) { skill in
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: skill.name).font(.body.weight(.medium))
                    Spacer()
                    Text(verbatim: forWhom(skill)).font(.callout).foregroundStyle(.secondary)
                }
                if !skill.description.isEmpty {
                    Text(verbatim: skill.description).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                }
            }
        }
    }

    /// The roles a skill is for, as handles; `default`, the agent of a project without a team, goes unsaid.
    private func forWhom(_ skill: PackSkill) -> String {
        let named = skill.roles.filter { $0 != "default" }
        if skill.roles.isEmpty || named.contains(where: { $0 == "*" || $0.lowercased() == "all" }) { return String(localized: "Every role") }
        return (named.isEmpty ? skill.roles : named).map { "@" + $0 }.joined(separator: ", ")
    }

    /// Each project, with a switch that links the pack to it.
    private var projectsSection: some View {
        Section {
            if projects.projects.isEmpty {
                Text("No projects yet.").foregroundStyle(.secondary)
            }
            ForEach(projects.projects) { project in
                Toggle(isOn: Binding(get: { project.packs.contains(pack.id) }, set: { on in
                    workspaces.workspace(for: project).changeProject { changed in
                        changed.packs.removeAll { $0 == pack.id }
                        if on { changed.packs.append(pack.id) }
                    }
                })) {
                    Text(verbatim: project.name)
                }
            }
        } header: {
            Text("Linked to")
        } footer: {
            Text("A project’s own rules and skills come on top of its packs’.")
        }
    }
}
