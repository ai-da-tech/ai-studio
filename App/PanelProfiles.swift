import CodeEditing
import SwiftUI

struct PanelProfiles: View {
    let project: ProjectView
    let close: () -> Void
    @AppStorage("editor.panelLayouts") private var data = Data()
    @State private var name = ""
    private var profiles: [EditorLayout] { (try? JSONDecoder().decode([EditorLayout].self, from: data)) ?? [] }
    var body: some View {
        VStack(alignment: .leading) {
            Text("Panel Layouts").font(.headline)
            List(profiles) { profile in
                HStack {
                    Button(profile.id) {
                        project.readingMode = nil
                        project.showsPanel = profile.files
                        project.filesOnRight = profile.right
                        project.showsTaskPanel = profile.chat
                        project.gitDockOpen = profile.git
                        project.workspace.runs.showsPanel = profile.runs
                        project.runPanelShare = profile.height
                        if let layout = CodeGitLayout(rawValue: profile.layout) { project.codeLayout = layout }
                        close()
                    }.buttonStyle(.link)
                    Spacer()
                    Button(role: .destructive) {
                        save(profiles.filter { $0.id != profile.id })
                    } label: { Image(systemName: "trash") }.buttonStyle(.borderless).help("Delete")
                }
            }
            HStack {
                TextField("Layout name", text: $name)
                Button("Save Layout") {
                    let item = EditorLayout(id: name, files: project.showsPanel, right: project.filesOnRight,
                                            chat: project.showsTaskPanel, git: project.gitDockOpen, runs: project.workspace.runs.showsPanel,
                                            height: project.runPanelShare, layout: project.codeLayout.rawValue)
                    save(profiles + [item])
                    name = ""
                }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profiles.contains { $0.id == name })
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: 500, height: 320)
    }
    private func save(_ items: [EditorLayout]) {
        if let encoded = try? JSONEncoder().encode(items) { data = encoded }
    }
}
