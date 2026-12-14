import Store
import SwiftUI

/// Edit Project → Automations: what agents look into in this project on their own — at a time of day or again and
/// again — the same ones Agents → Automations lists under the project's name (the user, 2026-12-14: a command a
/// project repeats is set in the project).
struct ProjectAutomationsSection: View {
    let project: Project
    let projects: ProjectList
    let automations: Automations
    @State private var editing: Automation?

    private var own: [Automation] { automations.automations.filter { $0.projectID == project.id } }

    var body: some View {
        Section {
            if own.isEmpty {
                Text("Nothing repeats in this project yet.").foregroundStyle(.secondary)
            }
            ForEach(own) { automation in
                AutomationCard(automation: automation, automations: automations, project: project, showsProject: false) { editing = automation }
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            Menu {
                Button("Repeatedly…") { editing = draft(.every(minutes: 60)) }
                Button("At a time of day…") { editing = draft(.daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])) }
            } label: {
                Label("Add Automation", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } header: {
            Text("Automations")
        } footer: {
            Text("A question or a check an agent of this project runs on its own while AI Studio is open: is the build green, what came into the queue, what changed overnight. It only looks — in the plan mode — and its answer lands in the Feed. Saved at once, apart from the rest of this window; all projects’ automations are on Agents → Automations.")
        }
        .sheet(item: $editing) { automation in
            AutomationSheet(automation: automation, projects: projects, ofProject: true) { saved in
                if let saved { automations.save(saved) }
                editing = nil
            }
        }
        #if DEBUG
        // `-StudioSheet projectAutomation` opens a new repeated one, for screenshots.
        .onAppear { if DebugSheet.wants("projectAutomation") { editing = draft(.every(minutes: 60)) } }
        #endif
    }

    private func draft(_ trigger: Automation.Trigger) -> Automation {
        Automation(name: "", trigger: trigger, projectID: project.id, agentID: project.agentIDs.first ?? "default", prompt: "")
    }
}
