import AgentKit
import Environments
import Foundation
import Observation
import Store
import UserNotifications

/// The automations and their runs: checked every minute while AI Studio is open, each run started as a task in
/// its project (or a chat), so it goes through approvals and the Inbox like any other work.
@MainActor
@Observable
final class Automations {
    private(set) var automations: [Automation] = []
    private(set) var runs: [AutomationRun] = []
    private(set) var errorMessage: String?
    private let store: AutomationStore?
    private let projects: ProjectList
    private let workspaces: TaskWorkspaces
    private let chats: ChatList
    private var checking = false

    static let interval: Duration = .seconds(60)

    init(store: AutomationStore?, projects: ProjectList, workspaces: TaskWorkspaces, chats: ChatList) {
        self.store = store
        self.projects = projects
        self.workspaces = workspaces
        self.chats = chats
        guard let store else { return }
        Task { [weak self] in
            do { for try await automations in store.changes() { self?.automations = automations } } catch { self?.errorMessage = error.localizedDescription }
        }
        Task { [weak self] in
            do { for try await runs in store.runChanges() { self?.runs = runs } } catch { self?.errorMessage = error.localizedDescription }
        }
        #if DEBUG
        // The demo's automations are for looking at.
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func automation(_ id: Automation.ID) -> Automation? {
        automations.first { $0.id == id }
    }

    func save(_ automation: Automation) {
        perform { store in
            if try store.all().contains(where: { $0.id == automation.id }) { try store.update(automation) } else { try store.add(automation) }
        }
    }

    func remove(_ automation: Automation) {
        perform { try $0.remove(automation.id) }
    }

    func setEnabled(_ isEnabled: Bool, for automation: Automation) {
        var changed = automation
        changed.isEnabled = isEnabled
        save(changed)
    }

    // MARK: Running

    /// Looks at every automation once and starts those that are due.
    func check(now: Date = .now) async {
        guard let store, !checking else { return }
        checking = true
        defer { checking = false }
        let today = Calendar.current.startOfDay(for: now)
        for automation in automations where automation.isEnabled {
            let runsToday = (try? store.runCount(of: automation.id, since: today)) ?? 0
            var head: (commit: String, branch: String)?
            if case .newCommits(let branch) = automation.trigger {
                guard let place = place(of: automation) else { continue }
                head = try? await GitCommits.head(of: branch, in: place.folder, on: place.host)
                if head == nil { continue }
            }
            switch automation.decide(now: now, runsToday: runsToday, head: head?.commit) {
            case .wait: break
            case .remember(let commit): perform { try $0.saw(commit, for: automation.id) }
            case .run(let commit): await run(automation, head: commit.map { ($0, head?.branch ?? "") }, scheduled: true)
            }
        }
    }

    /// Runs it now, whatever its trigger says; a commit trigger takes the commits since it last looked.
    func runNow(_ automation: Automation) {
        Task {
            var head: (String, String)?
            if case .newCommits(let branch) = automation.trigger, let place = place(of: automation),
               let found = try? await GitCommits.head(of: branch, in: place.folder, on: place.host) {
                head = (found.commit, found.branch)
            }
            await run(automation, head: head)
        }
    }

    /// `scheduled`: started by its trigger, not by the user; then it waits while its last task is still open.
    private func run(_ automation: Automation, head: (commit: String, branch: String)?, scheduled: Bool = false) async {
        let runID = UUID()
        // The previous review not done yet: no second task beside it. The commit it saw stays, so the next run,
        // once that task is done, takes every commit since.
        if scheduled, let projectID = automation.projectID, let project = projects.project(projectID),
           workspaces.workspace(for: project).tasks.contains(where: { task in
               if case .automation(automation.id, _) = task.source { task.status != .done } else { false }
           }) {
            // Not recorded: the branch is looked at every minute, and the feed would fill with skips.
            return
        }
        var reason = String(localized: "Scheduled")
        var context = ""
        if let head {
            let place = place(of: automation)
            let commits = await {
                guard let place, let old = automation.lastCommit else { return [String]() }
                return (try? await GitCommits.between(old, and: head.commit, in: place.folder, on: place.host)) ?? []
            }()
            let short = String(head.commit.prefix(7))
            if let old = automation.lastCommit, commits.count == 1 {
                // One commit: its hash and subject, so tasks of different pushes tell apart.
                reason = String(commits[0].prefix(80))
                context = "\n\nNew commit on \(head.branch), \(old.prefix(7))..\(short) (review with `git show \(short)`):\n" + commits[0]
            } else if let old = automation.lastCommit, !commits.isEmpty {
                reason = String(localized: "\(commits.count) new commits on \(head.branch)")
                context = "\n\nNew commits on \(head.branch), \(old.prefix(7))..\(short) (review with `git log` and `git diff \(old.prefix(7))..\(short)`):\n" + commits.joined(separator: "\n")
            } else {
                reason = String(localized: "\(head.branch) at \(short)")
                context = "\n\nThe branch \(head.branch) is at \(short)."
            }
        }
        let question = automation.prompt + context
        var record = AutomationRun(id: runID, automationID: automation.id, outcome: .started, reason: reason)
        if let projectID = automation.projectID {
            guard let project = projects.project(projectID) else {
                record.outcome = .failed
                record.error = String(localized: "The project is gone.")
                perform { try $0.record(record) }
                return
            }
            let workspace = workspaces.workspace(for: project)
            let title = "\(automation.name) · \(reason)"
            guard let task = workspace.create(title: title, details: question, source: .automation(id: automation.id, run: runID)) else {
                record.outcome = .failed
                record.error = workspace.errorMessage ?? String(localized: "The task couldn’t be made.")
                perform { try $0.record(record) }
                return
            }
            record.taskID = task.id
            perform { try $0.record(record, lastCommit: head?.commit) }
            let agent = workspace.agents.first { $0.id == automation.agentID } ?? workspace.agents[0]
            workspace.handOff(task, to: agent, note: question)
        } else {
            let chat = chats.start(title: "\(automation.name) · \(Date.now.formatted(date: .abbreviated, time: .shortened))", agentID: automation.agentID, question: question)
            record.chatID = chat?.id
            if chat == nil {
                record.outcome = .failed
                record.error = chats.errorMessage
            }
            perform { try $0.record(record, lastCommit: head?.commit) }
        }
    }

    /// Where a project automation's commits are: the main repository on the project's host.
    private func place(of automation: Automation) -> (host: any ProjectHost, folder: String)? {
        guard let id = automation.projectID, let project = projects.project(id), let folder = ProjectHosts.folders(of: project).first else { return nil }
        return (ProjectHosts.host(for: project), folder)
    }

    // MARK: The feed

    /// A run's result as the feed shows it: where its work is, its status, and the agent's latest words.
    struct Result {
        let project: Project?
        let task: ProjectTask?
        let chat: Chat?
        let answer: String?
    }

    func result(of run: AutomationRun) -> Result {
        if let taskID = run.taskID {
            for project in projects.projects {
                let workspace = workspaces.workspace(for: project)
                if let task = workspace.task(taskID) {
                    return Result(project: project, task: task, chat: nil, answer: workspace.latestAnswer(of: taskID))
                }
            }
        }
        if let chatID = run.chatID, let chat = chats.chat(chatID) {
            return Result(project: nil, task: nil, chat: chat, answer: chats.latestAnswer(of: chatID))
        }
        return Result(project: nil, task: nil, chat: nil, answer: nil)
    }

    @discardableResult
    private func perform<T>(_ action: (AutomationStore) throws -> T) -> T? {
        guard let store else {
            errorMessage = String(localized: "AI Studio’s database isn’t open, so automations can’t be kept.")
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

/// Notifications for what matters: an automation's work that finished or needs the user.
enum Notifier {
    static func post(title: String, body: String, needsYou: Bool) {
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.subtitle = needsYou ? String(localized: "Needs you") : String(localized: "Done")
            content.body = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
