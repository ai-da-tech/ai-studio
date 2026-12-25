import AgentKit
import Environments
import Orchestration
import Store
import StudioArt
import SwiftUI

// Passing a task on to another project — the code done, to the project that deploys it. The task isn't moved: its
// branch, checkpoints and diff belong to this project's repositories. A new task is made there with what was done,
// given to one of that project's agents, who starts at once; each task keeps a link to the other.

extension TaskWorkspaces {
    /// The projects a task of `project` can be passed on to.
    func projects(besides project: Project) -> [Project] {
        projects().filter { $0.id != project.id }
    }

    /// Makes the task's follow-up in `project`, gives it to `agentID` — or the project's first agent, when it no longer
    /// has that one — with `note` and starts it; `by` is the agent that passed it, nil for the user. Returns the new
    /// task and who has it.
    @discardableResult
    func pass(_ task: ProjectTask, from source: TaskWorkspace, to project: Project, agent agentID: String, note: String, by: String? = nil) throws -> (task: ProjectTask, agent: String) {
        let target = workspace(for: project)
        guard let agent = target.agents.first(where: { $0.id == agentID }) else {
            throw HostFailure(String(localized: "Agent @\(agentID) is unavailable"))
        }
        let entries = (try? source.store?.entries(of: task.id)) ?? []
        let details = task.handover(projectName: source.project.name, entries: entries, note: note)
        guard let made = target.create(title: task.title, details: details, source: .passed(project: source.project.id, task: task.id)) else {
            throw HostFailure(target.errorMessage ?? String(localized: "The task couldn’t be made in \(project.name)."))
        }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        target.handOff(made, to: agent, note: note.isEmpty ? String(localized: "Take this task on: it is passed on from \(source.project.name).") : note)
        // The task is made and at work there: a link that couldn't be kept here mustn't read as a failure, or it is
        // passed on twice.
        try? source.store?.append(TaskEntry(taskID: task.id, kind: .passedOn(project: project.id, projectName: project.name, task: made.id, agent: agent.id, note: note, by: by)))
        return (made, agent.id)
    }

    /// A task wherever it is, with its project — for the link between a task and the one it was passed on as. Read
    /// from its project's workspace when one is open — every project's is, for the sidebar — so a view showing its
    /// status follows it; from the database otherwise.
    func lookUp(_ taskID: ProjectTask.ID) -> (project: Project, task: ProjectTask)? {
        for workspace in workspaces.values {
            if let task = workspace.task(taskID) { return (workspace.project, task) }
        }
        guard let task = try? store?.task(taskID),
              let project = projects().first(where: { $0.id == task.projectID }) else { return nil }
        return (project, task)
    }
}

extension TaskWorkspace {
    /// `pass_to_project` for the agent that has the task, when there is another project to pass it to; not for a
    /// colleague asked a question, nor on an automation's run.
    func passTools(for taskID: ProjectTask.ID, by agentID: String) -> [any AgentKit.Tool] {
        guard let hub, let task = task(taskID), task.assignee == nil || task.assignee == agentID else { return [] }
        // Passing makes a top-level card in another project. Only a manual handover
        // may take a subtask out of its goal this way.
        guard task.parentID == nil else { return [] }
        if case .automation = task.source { return [] }
        let others = hub.projects(besides: project)
        guard !others.isEmpty else { return [] }
        let targets = others.map { PassToProjectTool.Target(name: $0.name, agents: Self.agents(of: $0).map(\.id)) }
        return [PassToProjectTool(targets: targets) { [weak self] name, agent, note in
            try await MainActor.run {
                guard let self, let hub = self.hub, let task = self.task(taskID),
                      let project = hub.projects(besides: self.project).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                    throw HostFailure("The project or the task is gone.")
                }
                if let reason = self.sessions[taskID]?.delegationRefusal() { throw HostFailure(reason) }
                guard task.assignee == nil || task.assignee == agentID else {
                    throw HostFailure("Only @\(task.assignee ?? ""), who has the task, can pass it on.")
                }
                // Not back where it came from: in Auto nobody is asked, and two projects must not pass a task to
                // and fro on their own (the user, 2026-12-16).
                var source = task.source
                for _ in 0..<20 {
                    guard case .passed(let from, let fromTask) = source else { break }
                    if from == project.id {
                        throw HostFailure("This task came from \(project.name): it isn't passed back there by an agent. Say what is left to the user instead.")
                    }
                    guard let earlier = hub.lookUp(fromTask) else { break }
                    source = earlier.task.source
                }
                let made = try hub.pass(task, from: self, to: project, agent: agent, note: note, by: agentID)
                return "Passed on: the task “\(made.task.title)” is now with @\(made.agent) in \(project.name), who has started on it. This task stays here."
            }
        }]
    }
}

/// Passing a task on to another project by hand: which project, which of its agents, what to do there.
struct PassToProjectSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    let finish: () -> Void
    @State private var projectID: Project.ID?
    @State private var agentID = ""
    @State private var note = ""
    @State private var error: String?

    private var others: [Project] { workspace.hub?.projects(besides: workspace.project) ?? [] }
    private var target: Project? {
        guard let projectID else { return others.first }
        return others.first { $0.id == projectID }
    }
    private var agents: [AgentProfile] { target.map(TaskWorkspace.agents(of:)) ?? [] }
    private var selectedAgent: String {
        agentID.isEmpty ? (agents.first?.id ?? "") : agentID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Pass to Another Project", subtitle: "A new task is made there with this one’s description, commits, pull requests and last answer; this task stays here")
            Divider()
            Form {
                Picker("Project", selection: Binding(get: { target?.id }, set: {
                    projectID = $0
                    agentID = ""
                })) {
                    if target == nil { Text("Select a project").tag(nil as Project.ID?) }
                    ForEach(others) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                }
                Picker("Agent", selection: Binding(get: { selectedAgent }, set: { agentID = $0 })) {
                    if selectedAgent.isEmpty {
                        Text("No agents").tag("")
                    } else if !agents.contains(where: { $0.id == selectedAgent }) {
                        Text("Agent @\(selectedAgent) is unavailable").tag(selectedAgent).disabled(true)
                    }
                    ForEach(agents) { agent in
                        Text(verbatim: "@\(agent.id)").tag(agent.id)
                    }
                }
                // The note under its own header, its lines from the left: beside a label they ran to the right edge.
                Section {
                    TextField("What to do there", text: $note, prompt: Text("Deploy the release-1.4 branch to stage with the site playbook; run --check first"), axis: .vertical)
                        .lineLimit(3...8)
                        .labelsHidden()
                } header: {
                    Text("What to do there")
                } footer: {
                    Text("The other project sees none of this one’s files: name the branch, commit, tag or version, and the environment.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error {
                    Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: finish)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Pass On") {
                    guard let target, let hub = workspace.hub else { return }
                    do {
                        try hub.pass(task, from: workspace, to: target, agent: selectedAgent, note: note)
                        finish()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(target == nil || !agents.contains { $0.id == selectedAgent } || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 440)
        .onChange(of: target?.id, initial: true) {
            projectID = target?.id ?? projectID
            agentID = selectedAgent
            error = nil
        }
    }
}
