import AgentKit
import Foundation
import Observation
import Store

/// A project's tasks while its page is open: the list and each opened task's history, kept in step with the
/// database, and one agent session per task. Giving a task to an agent, handing it on and its status go
/// through here.
@MainActor
@Observable
final class TaskWorkspace {
    /// Kept current when the project is edited.
    var project: Project
    private(set) var tasks: [ProjectTask] = []
    private(set) var entries: [ProjectTask.ID: [TaskEntry]] = [:]
    private(set) var errorMessage: String?
    private let store: TaskStore?
    private var sessions: [ProjectTask.ID: AgentSession] = [:]
    private var watched: Set<ProjectTask.ID> = []

    init(project: Project, store: TaskStore?) {
        self.project = project
        self.store = store
        guard let store else { return }
        Task { [weak self, projectID = project.id] in
            do {
                for try await tasks in store.changes(in: projectID) { self?.tasks = tasks }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// The project's agents, in the order AI Studio lists them; `@default` when it has none.
    var agents: [AgentProfile] {
        let chosen = AgentProfile.builtIn.filter { project.agentIDs.contains($0.id) }
        return chosen.isEmpty ? [.general] : chosen
    }

    func task(_ id: ProjectTask.ID) -> ProjectTask? {
        tasks.first { $0.id == id }
    }

    @discardableResult
    func create(title: String, details: String) -> ProjectTask? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return perform { try $0.add(ProjectTask(projectID: project.id, title: title, details: details.trimmingCharacters(in: .whitespacesAndNewlines))) }
    }

    func rename(_ task: ProjectTask, to title: String, details: String) {
        var task = task
        task.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        task.details = details
        guard !task.title.isEmpty else { return }
        perform { try $0.update(task) }
    }

    func setStatus(_ status: TaskStatus, of task: ProjectTask) {
        perform { try $0.setStatus(status, of: task.id) }
    }

    func remove(_ task: ProjectTask) {
        sessions[task.id]?.stop()
        sessions[task.id] = nil
        perform { try $0.remove(task.id) }
    }

    /// Starts keeping the task's history in step with the database.
    func watchEntries(of id: ProjectTask.ID) {
        guard let store, watched.insert(id).inserted else { return }
        Task { [weak self] in
            do {
                for try await entries in store.entryChanges(of: id) { self?.entries[id] = entries }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// The task's conversation with its agents, made the first time it is asked for.
    func session(for task: ProjectTask) -> AgentSession {
        if let session = sessions[task.id] { return session }
        let folder: URL? = if case .local(let path) = project.environment { URL(filePath: path) } else { nil }
        let agent = agents.first { $0.id == task.assignee } ?? agents.first(where: { $0.id == "dev" }) ?? agents[0]
        let session = AgentSession(agent: agent, folder: folder)
        let taskID = task.id
        session.briefing = { [weak self] in
            guard let self, let task = self.task(taskID) else { return nil }
            return task.briefing(projectName: self.project.name, entries: self.entries[taskID] ?? [])
        }
        session.onTurnFinished = { [weak self] turn in self?.keep(turn, of: taskID) }
        sessions[task.id] = session
        watchEntries(of: task.id)
        return session
    }

    /// Asks the task's current agent; a task with nobody on it, or asked of another agent, passes to that agent first.
    func ask(_ question: String, about task: ProjectTask) {
        let session = session(for: task)
        if task.assignee != session.agent.id {
            perform { try $0.handOff(task.id, to: session.agent.id, note: "") }
            session.startFresh()
        }
        setStatus(.running, of: task)
        session.ask(question)
    }

    /// Hands the task with its history to `agent` and sets it to work, with the note as its first instruction.
    func handOff(_ task: ProjectTask, to agent: AgentProfile, note: String) {
        let session = session(for: task)
        perform { try $0.handOff(task.id, to: agent.id, note: note) }
        session.agent = agent
        session.startFresh()
        setStatus(.running, of: task)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        session.ask(note.isEmpty ? String(localized: "Take over this task: look at what was done and carry on.") : note)
    }

    /// Follows the session: waiting while it asks the user, running again once answered.
    func approvalChanged(_ isWaiting: Bool, for task: ProjectTask) {
        guard let current = self.task(task.id) else { return }
        if isWaiting, current.status == .running { setStatus(.waiting, of: current) }
        if !isWaiting, current.status == .waiting, sessions[task.id]?.isRunning == true { setStatus(.running, of: current) }
    }

    private func keep(_ turn: AgentSession.Turn, of taskID: ProjectTask.ID) {
        let steps = turn.transcript.steps.map { $0.subject.isEmpty ? $0.tool : "\($0.tool) \($0.subject)" }
        perform { try $0.append(TaskEntry(taskID: taskID, kind: .turn(agentID: turn.agentID, prompt: turn.question, answer: turn.transcript.text, steps: steps, error: turn.errorMessage))) }
        if let task = task(taskID), task.status == .running || task.status == .waiting {
            setStatus(turn.errorMessage == nil ? .review : .waiting, of: task)
        }
    }

    @discardableResult
    private func perform<T>(_ action: (TaskStore) throws -> T) -> T? {
        guard let store else {
            errorMessage = String(localized: "AI Studio’s database isn’t open, so tasks can’t be kept.")
            return nil
        }
        do {
            let result = try action(store)
            errorMessage = nil
            return result
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// The workspace of every project opened since AI Studio started, so switching projects keeps their sessions.
@MainActor
@Observable
final class TaskWorkspaces {
    private let store: TaskStore?
    private var workspaces: [Project.ID: TaskWorkspace] = [:]

    init(store: TaskStore?) {
        self.store = store
    }

    func workspace(for project: Project) -> TaskWorkspace {
        if let workspace = workspaces[project.id] {
            if workspace.project != project { workspace.project = project }
            return workspace
        }
        let workspace = TaskWorkspace(project: project, store: store)
        workspaces[project.id] = workspace
        return workspace
    }
}
