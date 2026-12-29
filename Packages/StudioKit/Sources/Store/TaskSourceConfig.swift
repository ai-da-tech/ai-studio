import Foundation

/// Where a project's tasks come from besides the user: a tracker whose open items matching a filter become
/// tasks, kept in step as they change upstream (docs/ROADMAP.md, stage 3.2).
public struct TaskSourceConfig: Identifiable, Hashable, Sendable, Codable {
    public enum Kind: Hashable, Sendable, Codable {
        /// A GitHub repository's issues, as `owner/repo`; pull requests are left out.
        case githubIssues(repository: String)
        /// A GitHub repository's open pull requests that wait for something: a review, or work on the changes
        /// a reviewer asked for.
        case githubPullRequests(repository: String, waitingFor: PullRequestWait)
        /// GitHub Actions workflows whose latest run on `branch` failed (the default branch when empty);
        /// a task per workflow, done when it passes again.
        case githubFailingCI(repository: String, branch: String)
        /// A Linear team's open issues, by the team's key such as `ENG`.
        case linear(team: String)
        /// Jira issues an open-ended JQL query finds on a site such as `https://acme.atlassian.net`, read as
        /// `email` with an API token from the keychain; done ones are left out.
        case jira(site: String, email: String, jql: String)
        /// A GitLab project's open issues, on gitlab.com or a company's server such as `https://gitlab.acme.com`,
        /// the project as its path `group/sub/app`; read with that server's token from the keychain.
        case gitlabIssues(server: String, project: String)
        /// A GitLab project's open merge requests that aren't drafts: a task to review each.
        case gitlabMergeRequests(server: String, project: String)
        /// A GitHub project board (Projects), an organisation's or a user's by its number: its issues, pull requests
        /// and drafts, with the board's Status column as their state.
        case githubProject(owner: String, number: Int)
        /// YouTrack issues a search query finds, on a server such as `https://acme.youtrack.cloud`; resolved ones
        /// are left out. Read with a permanent token from the keychain.
        case youTrack(server: String, query: String)
        /// An OpenProject project's open work packages, by the project's identifier; read with an API key.
        case openProject(server: String, project: String)
        /// A Redmine project's open issues, by the project's identifier; read with an API key.
        case redmine(server: String, project: String)
    }

    public enum PullRequestWait: String, Hashable, Sendable, Codable, CaseIterable {
        /// Not approved yet: a task to review it.
        case review
        /// A reviewer asked for changes: a task to make them.
        case changes
    }

    public var id: UUID
    public var kind: Kind
    /// Labels an item must all have; any item when empty.
    public var labels: [String]
    /// Only items assigned to this login; `none` for unassigned ones, anyone's when nil.
    public var assignee: String?
    /// The agent new tasks go to at once, without `@`; nil leaves them queued for the user.
    public var handTo: String?
    public var isEnabled: Bool
    /// How often it is read, in seconds; `minimumRefresh` when nil, never more often (the user, 2026-12-14: a
    /// tracker isn't asked more than once in 30 seconds).
    public var refreshSeconds: Int?

    public static let minimumRefresh = 30
    public static let refreshChoices = [30, 60, 120, 300, 600, 900, 1800, 3600]

    /// The time between two reads, never under `minimumRefresh`.
    public var refreshInterval: Int { max(Self.minimumRefresh, refreshSeconds ?? Self.minimumRefresh) }

    public init(id: UUID = UUID(), kind: Kind, labels: [String] = [], assignee: String? = nil, handTo: String? = nil, isEnabled: Bool = true,
                refreshSeconds: Int? = nil) {
        self.id = id
        self.refreshSeconds = refreshSeconds
        self.kind = kind
        self.labels = labels
        self.assignee = assignee
        self.handTo = handTo
        self.isEnabled = isEnabled
    }

    /// `owner/repo` and the filter, for lists.
    public var title: String {
        var text: String
        switch kind {
        case .githubIssues(let repository): text = repository + " issues"
        case .githubPullRequests(let repository, let wait): text = repository + (wait == .review ? " PRs to review" : " PRs with changes asked")
        case .githubFailingCI(let repository, let branch): text = repository + " CI" + (branch.isEmpty ? "" : " on " + branch)
        case .linear(let team): text = "Linear " + team
        case .jira(let site, _, let jql):
            return "Jira " + (URL(string: site)?.host() ?? site) + (jql.isEmpty ? "" : " · " + jql)
        case .gitlabIssues(_, let project): text = project + " issues"
        case .gitlabMergeRequests(_, let project): text = project + " MRs to review"
        case .githubProject(let owner, let number): text = "\(owner) project #\(number)"
        case .youTrack(let server, let query):
            return "YouTrack " + Self.host(server) + (query.isEmpty ? "" : " · " + query)
        case .openProject(let server, let project): text = "OpenProject " + Self.host(server) + " · " + project
        case .redmine(let server, let project): text = "Redmine " + Self.host(server) + " · " + project
        }
        if !labels.isEmpty { text += " · " + labels.joined(separator: ", ") }
        if let assignee { text += " · @" + assignee }
        return text
    }

    /// The tracker's name alone — GitHub, GitLab, Jira, Linear — for the task's history.
    public var tracker: String {
        switch kind {
        case .githubIssues, .githubPullRequests, .githubFailingCI: "GitHub"
        case .gitlabIssues, .gitlabMergeRequests: "GitLab"
        case .jira: "Jira"
        case .linear: "Linear"
        case .githubProject: "GitHub"
        case .youTrack: "YouTrack"
        case .openProject: "OpenProject"
        case .redmine: "Redmine"
        }
    }

    /// A server's host, for titles.
    public static func host(_ server: String) -> String {
        URL(string: server.hasPrefix("http") ? server : "https://" + server)?.host() ?? server
    }

    /// Whether labels and an assignee narrow this kind of source.
    public var takesFilters: Bool {
        switch kind {
        case .githubIssues, .githubPullRequests, .linear, .gitlabIssues, .gitlabMergeRequests, .githubProject, .openProject, .redmine: true
        case .githubFailingCI, .jira, .youTrack: false
        }
    }

    /// GitHub's `owner/repo` for a repository's clone URL, when it is on github.com.
    public static func gitHubRepository(from url: String) -> String? {
        var path: Substring
        if let range = url.range(of: "github.com/") ?? url.range(of: "github.com:") {
            path = url[range.upperBound...]
        } else {
            return nil
        }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        if path.hasSuffix("/") { path = path.dropLast() }
        let parts = path.split(separator: "/")
        guard parts.count == 2 else { return nil }
        return "\(parts[0])/\(parts[1])"
    }
}

/// One item of a task source as it is now: an issue, its text and whether it is still open.
/// Where an item is in its tracker's own flow, whatever the tracker calls its states: Jira's status categories,
/// Linear's state types.
public enum TrackerPhase: String, Hashable, Sendable {
    case toDo, inProgress, done
}

public struct SourceItem: Hashable, Sendable {
    public var attachmentNames: [String] = []
    /// Its id in the source, such as `owner/repo#12`.
    public let reference: String
    public let title: String
    public let details: String
    public let url: String
    public let isOpen: Bool
    /// The state as the tracker names it — "В разработке", "In Review" — where it has states beyond open and closed.
    public let state: String?
    public let phase: TrackerPhase?
    /// Closed without being done: cancelled, won't do, not planned, a pull request closed unmerged.
    public let isCancelled: Bool
    /// Who has it, where the tracker says; the Team page's lanes go by it.
    public var assignee: TeamMember?
    /// Whether it is assigned to the user whose account the source reads with; nil where the tracker doesn't say.
    public var isMine: Bool?
    /// When it last changed, and its priority by the tracker's name, where read.
    public var updated: Date?
    public var priority: String?
    /// When it is due, and when work on it started, where the tracker says: the Team page's overdue and stuck.
    public var due: Date?
    public var started: Date?

    public init(reference: String, title: String, details: String, url: String, isOpen: Bool, state: String? = nil, phase: TrackerPhase? = nil,
                isCancelled: Bool = false, assignee: TeamMember? = nil, updated: Date? = nil, priority: String? = nil, due: Date? = nil,
                started: Date? = nil) {
        self.due = due
        self.started = started
        self.assignee = assignee
        self.updated = updated
        self.priority = priority
        self.reference = reference
        self.title = title
        self.details = details
        self.url = url
        self.isOpen = isOpen
        self.state = state
        self.phase = phase
        self.isCancelled = !isOpen && (isCancelled || Self.namesCancelling(state))
    }

    /// Words trackers' cancelling states are called by, in English and Russian.
    public static func namesCancelling(_ state: String?) -> Bool {
        guard let state = state?.lowercased(), !state.isEmpty else { return false }
        return ["cancel", "won't", "wont do", "not planned", "rejected", "declined", "отмен", "отклон", "не будет", "не делаем"].contains { state.contains($0) }
    }
}

/// A task a sync took away, with what its worktree was.
public struct CancelledTask: Sendable, Equatable {
    public let id: UUID
    public let branch: String?
    public let folders: [String: String]
    public init(id: UUID, branch: String? = nil, folders: [String: String] = [:]) {
        self.id = id
        self.branch = branch
        self.folders = folders
    }
}

/// What a sync changed.
public struct SourceSyncResult: Sendable, Equatable {
    public var attachmentError: String?
    /// File names from the issue list, keyed by tracker reference for the subsequent download pass.
    public var attachmentNames: [String: [String]] = [:]
    public var created: [ProjectTask] = []
    /// Reimported cards must not be handed to an agent as new work.
    public var restored: Set<UUID> = []
    public var updated = 0
    public var closed = 0
    /// The tasks under the ones closed, done with them.
    public var closedSubtasks: [ProjectTask] = []
    public var reopened = 0
    /// Tasks whose items were cancelled in their tracker, taken away.
    public var cancelled = 0
    /// The tasks taken away with them (subtasks too): their worktrees are still on disk, for the caller to remove
    /// once the transaction is over.
    public var cancelledTasks: [CancelledTask] = []
    /// Tracker comments brought into tasks' histories.
    public var comments = 0
    /// The tasks that got them, with how many each: the user is shown something happened there.
    public var commented: [UUID: Int] = [:]

    public init() {}
}
