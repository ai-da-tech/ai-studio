import Calls
import Store
import StudioArt
import SwiftUI

/// The tasks that came of a call: the agent proposes them, the user keeps the ones to make — their titles editable —
/// and picks the project they go to. The user's own are ticked; what others will do is left for the user to choose.
struct CallTasksSheet: View {
    let meeting: Meeting
    let calls: CallRecorder
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @Environment(\.dismiss) private var dismiss
    @State private var projectID: UUID?
    @State private var picked: Set<ProposedTask.ID> = []
    @State private var seen = false

    private var proposals: Binding<[ProposedTask]> {
        Binding(get: { calls.proposals[meeting.id] ?? [] }, set: { calls.proposals[meeting.id] = $0 })
    }

    private var project: Project? { projects.projects.first { $0.id == projectID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Tasks from the Call").font(.title3.weight(.semibold))
                Text(verbatim: meeting.title).font(.callout).foregroundStyle(.secondary)
            }
            .padding(20)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Picker("Project", selection: $projectID) {
                    ForEach(projects.projects) { project in Text(verbatim: project.name).tag(UUID?.some(project.id)) }
                }
                if calls.proposing.contains(meeting.id) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("@\(calls.agent.id) reads the call…").foregroundStyle(.secondary)
                    }
                } else if proposals.wrappedValue.isEmpty {
                    Text("No tasks came of the call. Ask again after changing the project or the summary, or add them on the project’s board.")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(proposals) { $task in
                            TaskProposalRow(task: $task, isPicked: Binding(get: { picked.contains(task.id) },
                                                                           set: { if $0 { picked.insert(task.id) } else { picked.remove(task.id) } }))
                        }
                    } footer: {
                        Text("Each task says which call it came from. Yours are ticked; what the others will do is left for you to choose.")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 260)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Button("Ask Again", systemImage: "arrow.clockwise") {
                    calls.proposeTasks(for: meeting, project: project)
                }
                .disabled(calls.proposing.contains(meeting.id))
                .help("The agent reads the call again for this project")
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(picked.isEmpty ? String(localized: "Create Tasks") : String(localized: "Create \(picked.count) Tasks")) { create() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked.isEmpty || project == nil || calls.proposing.contains(meeting.id))
            }
            .padding(16)
        }
        .frame(width: 600, height: 560)
        .onAppear {
            projectID = meeting.projectID ?? calls.projectID ?? projects.projects.first?.id
            pickMine()
        }
        .onChange(of: calls.proposals[meeting.id]) { pickMine() }
    }

    /// The user's own tasks are ticked when the proposals come.
    private func pickMine() {
        let tasks = calls.proposals[meeting.id] ?? []
        let ids = Set(tasks.map(\.id))
        picked = picked.intersection(ids)
        guard !seen, !tasks.isEmpty else { return }
        seen = true
        picked = Set(tasks.filter(\.isMine).map(\.id))
    }

    private func create() {
        guard let project else { return }
        let tasks = proposals.wrappedValue.filter { picked.contains($0.id) }
        let workspace = workspaces.workspace(for: project)
        let made = calls.create(tasks, from: meeting, in: workspace)
        if made == tasks.count {
            dismiss()
        } else {
            calls.errorMessage = workspace.errorMessage ?? String(localized: "Some tasks couldn’t be made.")
        }
    }
}

private struct TaskProposalRow: View {
    @Binding var task: ProposedTask
    @Binding var isPicked: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("Make this task", isOn: $isPicked)
                .labelsHidden()
                .toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 4) {
                // In a form a field shows its label beside it; here the title alone, editable in place.
                TextField("Title", text: $task.title)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                if !task.details.isEmpty {
                    Text(verbatim: task.details)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !task.isMine {
                    Label(task.owner, systemImage: "person")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
