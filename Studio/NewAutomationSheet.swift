import Store
import SwiftUI

struct NewAutomationSheet: View {
    let projects: ProjectList
    let automations: Automations
    let jobs: ServerJobs
    var project: Project?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var destination: Destination = .mac
    @State private var release: GitLabRelease.Provider?
    @State private var local: Automation?
    @State private var remote: ServerJob?

    private enum Destination { case mac, server }

    var body: some View {
        if let local {
            AutomationSheet(automation: local, projects: projects, ofProject: project != nil) { saved in
                if let saved { automations.save(saved) }
                dismiss()
            }
        } else if let remote {
            ServerJobSheet(job: remote, jobs: jobs, projects: projects) { dismiss() }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("New Automation…").font(.title2.bold())
                TextField("Name", text: $name)
                Picker("Run on", selection: $destination) {
                    Text("This Mac").tag(Destination.mac)
                    Text("SSH server").tag(Destination.server)
                }.pickerStyle(.segmented)
                if destination == .mac {
                    Text("An agent runs your instructions while AI Studio is open. Project tools use the project’s environment.")
                } else {
                    Picker("Action", selection: $release) {
                        Text("Command").tag(nil as GitLabRelease.Provider?)
                        Text("GitLab release").tag(Optional(GitLabRelease.Provider.gitlab))
                        Text("GitHub release").tag(Optional(GitLabRelease.Provider.github))
                    }
                    Text("The server runs a script or release independently. Use credentials stored on the server. Never paste secrets into commands.")
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Continue", action: configure).keyboardShortcut(.defaultAction)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(24).frame(width: 540)
        }
    }

    private func configure() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if destination == .mac {
            var draft = Automation.morningSummary(projectID: project?.id)
            draft.name = title
            draft.agentID = project.flatMap { TaskWorkspace.agents(of: $0).first?.id } ?? ChatList.agents.first?.id ?? "default"
            local = draft
        } else {
            var draft = ServerJob.draft(for: project)
            if let release { draft.release = GitLabRelease(provider: release) }
            draft.name = title
            remote = draft
        }
    }
}
