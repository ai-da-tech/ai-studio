import AppKit
import AgentKit
import BuiltinTools
import Environments
import Foundation
import Observation
import Orchestration
import Store
import UserNotifications

/// The automations — scenarios on a schedule — and their runs: checked every minute while AI Studio is open, each
/// run started in the plan mode as a task in its project (or a chat), its answer shown in the Feed.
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

    /// Looks at every automation once and starts those whose time has come.
    func check(now: Date = .now) async {
        // A Focus that pauses automations holds what would start on its own; by hand and from Shortcuts still run.
        guard store != nil, !FocusSettings.pausesAutomations else { return }
        for automation in automations where automation.isDue(now: now) {
            run(automation, reason: String(localized: "Scheduled"), scheduled: true)
        }
    }

    func runNow(_ automation: Automation) {
        run(automation, reason: String(localized: "Run now"))
    }

    /// Run by Shortcuts' “Run Automation”, beside a task of an earlier run still open.
    func runFromShortcut(_ automation: Automation) async {
        run(automation, reason: String(localized: "From Shortcuts"))
    }

    /// Starts the scenario in the plan mode, so it only looks: a task in its project, or a chat. `scheduled`:
    /// started by its time, not the user; then it waits while its last task is still open.
    private func run(_ automation: Automation, reason: String, scheduled: Bool = false) {
        let runID = UUID()
        if scheduled, let projectID = automation.projectID, let project = projects.project(projectID),
           workspaces.workspace(for: project).tasks.contains(where: { task in
               // Done is the user's to set (2026-12-16): an earlier run's task left waiting doesn't stop the next.
               if case .automation(automation.id, _) = task.source { task.status == .running || task.status == .queued } else { false }
           }) {
            return
        }
        // The attached files as they are now: a runbook edited since is read as edited.
        let question = automation.promptWithFiles() + "\n\n" + Self.when(last: automation.lastRunAt)
        var record = AutomationRun(id: runID, automationID: automation.id, outcome: .started, reason: reason)
        let title = "\(automation.name) · \(Date.now.formatted(date: .abbreviated, time: .shortened))"
        if let projectID = automation.projectID {
            guard let project = projects.project(projectID) else {
                record.outcome = .failed
                record.error = String(localized: "The project is gone.")
                perform { try $0.record(record) }
                return
            }
            let workspace = workspaces.workspace(for: project)
            guard let agent = workspace.agents.first(where: { $0.id == automation.agentID }) else {
                record.outcome = .failed
                record.error = String(localized: "Agent @\(automation.agentID) is unavailable")
                perform { try $0.record(record) }
                return
            }
            guard let task = workspace.create(title: title, details: automation.prompt, source: .automation(id: automation.id, run: runID)) else {
                record.outcome = .failed
                record.error = workspace.errorMessage ?? String(localized: "The task couldn’t be made.")
                perform { try $0.record(record) }
                return
            }
            record.taskID = task.id
            perform { try $0.record(record) }
            workspace.automationTurns.insert(task.id)
            // A task's run can flag its answer for the user (`flag_for_user`); a chat's has nowhere to wait.
            workspace.handOff(task, to: agent, note: question + " " + AutomationTurn.flagRule, mode: .plan)
        } else {
            guard ChatList.agents.contains(where: { $0.id == automation.agentID }) else {
                record.outcome = .failed
                record.error = String(localized: "Agent @\(automation.agentID) is unavailable")
                perform { try $0.record(record) }
                return
            }
            let chat = chats.start(title: title, agentID: automation.agentID, question: question, mode: .plan)
            record.chatID = chat?.id
            if chat == nil {
                record.outcome = .failed
                record.error = chats.errorMessage
            }
            perform { try $0.record(record) }
        }
    }

    /// What "now" and "since last time" are, for a scenario asking what changed.
    static func when(last: Date?, now: Date = .now) -> String {
        var line = "It is now \(now.formatted(date: .complete, time: .shortened))."
        if let last { line += " This scenario last ran \(last.formatted(date: .complete, time: .shortened)); \"since then\" means since that time." }
        return line + " Only look — change nothing — and answer briefly in the user's language; say plainly when there is nothing new."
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

/// Notifications for what matters: an agent that finished or needs the user, an automation's work, news from a
/// tracker. A click opens the task. Settings → Agents at Work turns each kind off; a Focus filter can quiet them.
enum Notifier {
    static let agentsKey = "NotifyAgents"
    static let trackerKey = "NotifyTracker"

    /// Whether an agent finishing or asking tells the user.
    static var aboutAgents: Bool { UserDefaults.standard.object(forKey: agentsKey) as? Bool ?? true }
    /// Whether new comments and tasks from trackers do.
    static var aboutTracker: Bool { UserDefaults.standard.object(forKey: trackerKey) as? Bool ?? true }

    static func post(title: String, body: String, needsYou: Bool, subtitle: String? = nil, task: UUID? = nil, approval: UUID? = nil) {
        guard FocusSettings.allows(needsYou: needsYou) else { return }
        #if DEBUG
        // A copy started for screenshots says nothing.
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.subtitle = subtitle ?? (needsYou ? String(localized: "Needs you") : String(localized: "Done"))
            content.body = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
            content.sound = .default
            if let task {
                content.userInfo = ["task": task.uuidString]
                // One notification per task: a newer one replaces the older.
                content.threadIdentifier = task.uuidString
                // A request for a tool is answered from the notification itself — Allow once or Deny — so the window
                // keeps the page it shows, and its approval stays bound to this task and this request.
                if let approval {
                    content.categoryIdentifier = ApprovalDesk.category
                    content.userInfo["approval"] = approval.uuidString
                }
            }
            try? await center.add(UNNotificationRequest(identifier: task.map { $0.uuidString + "." + UUID().uuidString } ?? UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Whether the user looks at the task now — AI Studio in front with it open — and needs no notification.
    @MainActor static func isInView(_ task: UUID, shown: UUID?) -> Bool {
        NSApp.isActive && shown == task
    }
}

/// Shows notifications while AI Studio is in front too, and opens the task a click is on.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationRouter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let id = (info["task"] as? String).flatMap(UUID.init) else { return }
        if let request = (info["approval"] as? String).flatMap(UUID.init) {
            switch response.actionIdentifier {
            case ApprovalDesk.allowAction:
                await MainActor.run { ApprovalDesk.resolve(request, of: id, .once) }
                return
            case ApprovalDesk.denyAction:
                await MainActor.run { ApprovalDesk.resolve(request, of: id, .deny) }
                return
            case ApprovalDesk.openAction:
                break
            default:
                // A click on the banner itself leaves the main window as it is — an agent may be looking at it — and
                // shows the question in a small window of its own, unless Settings → Agents at Work says to open the task.
                if ApprovalStyle.chosen != .task, await MainActor.run(body: { ApprovalDesk.show(request, of: id) }) { return }
            }
        }
        await MainActor.run { SidebarItem.openTask(id) }
    }
}

/// Requests for a tool, answered without opening the task: the notification's Allow and Deny act on the session that
/// asked. Only this one request is answered — a notification left from an earlier one does nothing — and nothing
/// here allows more than the one call.
@MainActor
enum ApprovalDesk {
    nonisolated static let category = "tool-approval"
    static let allowAction = "tool-approval.allow"
    static let denyAction = "tool-approval.deny"
    static let openAction = "tool-approval.open"

    private struct Waiting {
        weak var session: AgentSession?
        let title: String
    }
    private static var sessions: [UUID: Waiting] = [:]

    static func register() {
        let actions = [
            UNNotificationAction(identifier: allowAction, title: String(localized: "Allow once"), options: []),
            UNNotificationAction(identifier: denyAction, title: String(localized: "Deny"), options: [.destructive]),
            UNNotificationAction(identifier: openAction, title: String(localized: "Open Task"), options: [.foreground]),
        ]
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: actions, intentIdentifiers: [], options: [])
        ])
    }

    /// Notes the session whose task asks, to answer from its notification.
    static func keep(_ session: AgentSession, for task: UUID, title: String) { sessions[task] = Waiting(session: session, title: title) }

    /// Shows the request in its own window, if it still waits; false when it was answered meanwhile.
    static func show(_ request: UUID, of task: UUID) -> Bool {
        guard let waiting = sessions[task], let session = waiting.session, session.approval?.id == request else { return false }
        ApprovalPanel.show(session, task: task, title: waiting.title)
        return true
    }

    static func resolve(_ request: UUID, of task: UUID, _ choice: AgentSession.Choice) {
        guard let session = sessions[task]?.session, let approval = session.approval, approval.id == request else { return }
        session.resolve(choice)
    }
}
