import AgentKit
import Orchestration
import Store
import TaskSources

/// The project's teams of people and automations' flags, for its agents.
extension TaskWorkspace {
    /// `team_board`, `team_assign`, `team_transition` for a project with teams of people, each team read and
    /// changed through its own source, as the Team page does.
    func teamTools() -> [any AgentKit.Tool] {
        let sources = project.taskSources.filter(TeamTrackers.follows)
        guard !project.peopleTeams.isEmpty, !sources.isEmpty else { return [] }
        let vault = vault, servers = project.mcpServers
        return TeamTools.tools(teams: project.peopleTeams) { team in
            // A team whose source is gone isn't read through another tracker.
            let source: TaskSourceConfig? = if let id = team.sourceID { sources.first { $0.id == id } } else { sources.first }
            guard let source else { throw TaskSourceError("The team’s source of issues is gone: pick one in the team’s settings on the Team page.") }
            return try TeamTrackers.tracker(for: source, vault: vault, mcpServers: servers)
        }
    }

    /// `flag_for_user` for an automation's run: its answer waits in the Inbox when it needs the user.
    func flagTools(for taskID: ProjectTask.ID) -> [any AgentKit.Tool] {
        guard let task = task(taskID), case .automation = task.source else { return [] }
        return [FlagForUserTool { [weak self] reason in
            await MainActor.run { self?.flaggedForUser[taskID] = reason }
        }]
    }
}
