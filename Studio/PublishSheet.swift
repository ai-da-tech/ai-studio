import Environments
import Secrets
import Store
import StudioArt
import SwiftUI
import TaskSources

/// Whether "Done" on a project's task first offers to commit the accepted changes and open a pull request.
enum PublishOnDone {
    static func isOn(for projectID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "PublishOnDone.\(projectID.uuidString)")
    }

    static func set(_ isOn: Bool, for projectID: UUID) {
        UserDefaults.standard.set(isOn, forKey: "PublishOnDone.\(projectID.uuidString)")
    }
}

extension TaskWorkspace {
    /// The main repository on the project's host, where accepted changes are committed.
    var publishPlace: (host: any ProjectHost, folder: String)? {
        guard let folder = ProjectHosts.folders(of: project).first else { return nil }
        return (ProjectHosts.host(for: project), folder)
    }

    /// For a sandbox project, where its commits go out from: the repository on this Mac, which reaches the
    /// sandbox's private clone through sbx's `sandbox-<name>` remote,
    /// and pushes with the user's own credentials.
    var sandboxHome: (host: any ProjectHost, folder: String, remote: String)? {
        guard project.environment.isIsolated else { return nil }
        let sandbox = ProjectSandbox(project: project)
        guard let folder = sandbox.hostFolders.first else { return nil }
        return (LocalHost(), folder.path(percentEncoded: false), "sandbox-\(sandbox.name)")
    }

    /// The pull request's description: what the task was, who worked on it, the last answer, and the issue it closes.
    func pullRequestBody(for task: ProjectTask, repository: String?) -> String {
        let entries = entries[task.id] ?? []
        var parts: [String] = []
        let details = task.details.trimmingCharacters(in: .whitespacesAndNewlines)
        if !details.isEmpty { parts.append(String(details.prefix(1500))) }
        var agents: [String] = []
        var answer = ""
        for entry in entries {
            if case .turn(let agent, _, let text, _, let error, _) = entry.kind {
                if !agents.contains(agent) { agents.append(agent) }
                if error == nil, !text.isEmpty { answer = text }
            }
        }
        if !answer.isEmpty { parts.append(String(answer.prefix(2500))) }
        if !agents.isEmpty { parts.append("Worked on in AI Studio by " + agents.map { "@\($0)" }.joined(separator: ", ") + ".") }
        // An issue of this repository is closed by the merge.
        if case .item(_, let reference, let url) = task.source, url.contains("/issues/"),
           let hash = reference.firstIndex(of: "#"), let repository, reference[..<hash] == repository {
            parts.append("Closes \(reference[hash...])")
        }
        return parts.joined(separator: "\n\n")
    }

    func publicationState(for task: ProjectTask, folder: String) async throws -> GitPublish.State {
        guard let place = publishPlace(for: task.id, folder: folder) else { throw HostFailure(String(localized: "This project’s changes can’t be published from here.")) }
        var state = try await GitPublish.state(of: place.folder, on: place.host)
        if place.ownCopy {
            let files = try await GitChanges.files(in: place.folder, on: place.host)
            guard !files.contains(where: { $0.kind == .conflicted }) else {
                throw HostFailure(String(localized: "Resolve conflicts before publishing."))
            }
            state.staged = files.map(\.path)
        }
        // A sandbox's clone has no GitHub remote of its own; the Mac's repository says where it goes.
        if let home = sandboxHome {
            let mac = try await GitPublish.state(of: home.folder, on: home.host)
            state.destination = mac.destination
            state.gitHubRepository = mac.gitHubRepository
            state.gitLabProject = mac.gitLabProject
        }
        return state
    }

    /// Commits what is accepted to its own branch, pushes it, opens the pull request when asked, and keeps the
    /// result in the task's history.
    fileprivate func publish(_ task: ProjectTask, job: Publication,
                             progress: @escaping @MainActor (String) -> Void) async throws -> URL? {
        let (folder, plan, review) = (job.folder, job.plan, job.review)
        guard let place = publishPlace(for: task.id, folder: folder) else { throw HostFailure(String(localized: "This project’s changes can’t be published from here.")) }
        let current = try await publicationState(for: task, folder: folder)
        guard GitPublish.canResume(current, preview: job.preview, branch: plan.branch, commit: job.commit) else {
            throw HostFailure(String(localized: "The branch, remote or file list changed. Reopen the publish window."))
        }
        if job.commit == nil && place.ownCopy {
            try await GitPublish.acceptAll(in: place.folder, on: place.host)
        }
        let report: @Sendable (GitPublish.Step) async -> Void = { step in
            let next = switch step {
            case .branched: String(localized: "Committing…")
            case .committed: String(localized: "Pushing…")
            case .pushed: String(localized: "Opening the pull request…")
            }
            await progress(next)
        }
        let commit: String
        if let saved = job.commit {
            commit = saved
        } else {
            commit = try await GitPublish.commit(plan, in: place.folder, on: place.host, progress: report)
            job.commit = commit
        }
        if !job.pushed {
            let committed = try await GitPublish.state(of: place.folder, on: place.host)
            guard committed.branch == plan.branch, committed.revision == commit,
                  sandboxHome != nil || committed.destination == job.preview.destination else {
                throw HostFailure(String(localized: "The branch, remote or file list changed. Reopen the publish window."))
            }
            progress(String(localized: "Pushing…"))
            if let home = sandboxHome {
                try await GitPublish.fetch(plan.branch, fromRemote: home.remote, in: home.folder, on: home.host)
                try await GitPublish.push(plan.branch, in: home.folder, on: home.host)
            } else {
                try await GitPublish.push(plan.branch, in: place.folder, on: place.host)
            }
            job.pushed = true
        }
        if review != nil { await report(.pushed) }
        var url: URL?
        switch review?.target {
        case .gitHub(let repository)?:
            let token = try? vault.read(TaskSourceSync.gitHubTokenAccount)
            url = try await GitHubPullRequestOpener(repository: repository, token: token)
                .open(title: review!.title, body: review!.body, head: plan.branch, base: review!.base).url
        case .gitLab(let project)?:
            guard let token = (try? KeychainSecret(account: GitLabMergeRequestOpener.tokenAccount(host: project.host)).read()) ?? nil else {
                throw HostFailure(String(localized: "The branch is pushed, but there is no GitLab token for \(project.host)."))
            }
            url = try await GitLabMergeRequestOpener(server: project.server, project: project.path, token: token)
                .open(title: review!.title, description: review!.body, source: plan.branch, target: review!.base).url
        case nil:
            break
        }
        record(TaskEntry(taskID: task.id, kind: .published(branch: plan.branch, commit: commit, pullRequest: url)))
        changes.refresh()
        return url
    }
}

/// Where a branch is proposed for review: a GitHub pull request or a GitLab merge request.
enum ReviewTarget: Sendable, Equatable {
    case gitHub(repository: String)
    case gitLab(GitPublish.GitLabProject)
}

struct ReviewRequest: Sendable {
    var target: ReviewTarget
    var title: String
    var body: String
    /// The branch it goes into.
    var base: String
}

@MainActor @Observable
private final class Publication: Identifiable {
    let folder: String
    let preview: GitPublish.State
    let plan: GitPublish.Plan
    let review: ReviewRequest?
    var commit: String?
    var pushed = false
    var completed = false
    var url: URL?
    var failure: String?

    init(folder: String, preview: GitPublish.State, plan: GitPublish.Plan, review: ReviewRequest?) {
        self.folder = folder
        self.preview = preview
        self.plan = plan
        self.review = review
    }
}

/// The Commit & Pull Request window: the branch, the message and the pull request, checked and changed by the
/// user before anything leaves the Mac.
struct PublishSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    /// Opened by "Done": the task is marked done once published, or without publishing.
    let marksDone: Bool
    let finish: () -> Void

    @State private var selected: String?
    @State private var jobs: [Publication] = []

    var body: some View {
        let folders = workspace.folders(for: task.id)
        let choices = workspace.sandboxHome == nil ? folders : Array(folders.prefix(1))
        let folder = selected.flatMap { choices.contains($0) ? $0 : nil } ?? choices.first ?? ""
        RepositoryPublishSheet(task: task, workspace: workspace, marksDone: marksDone, finish: finish,
                               folders: choices, folder: folder, jobs: $jobs, select: { selected = $0 })
            .id(folder)
    }
}

private struct RepositoryPublishSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    let marksDone: Bool
    let finish: () -> Void
    let folders: [String]
    let folder: String
    @Environment(\.dismiss) private var dismiss
    @Binding var jobs: [Publication]
    let select: @MainActor @Sendable (String) -> Void

    @State private var state: GitPublish.State?
    @State private var branch = ""
    @State private var baseBranch = ""
    @State private var message = ""
    @State private var opensPullRequest = true
    @State private var title = ""
    @State private var bodyText = ""
    @State private var progress: String?
    @State private var errorMessage: String?
    @State private var hasToken = false
    /// A GitLab token typed here, kept in the keychain for its server when publishing.
    @State private var gitLabToken = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Commit & Pull Request", subtitle: "The accepted changes go to a branch of their own, are pushed and proposed as a pull request")
            Divider()
            Form {
                if folders.count > 1 {
                    Picker("Repository", selection: Binding(get: { folder }, set: select)) {
                        ForEach(folders, id: \.self) { path in Text(verbatim: path).tag(path) }
                    }
                }
                if !jobs.isEmpty {
                    Section("Publication queue") {
                        ForEach(jobs) { job in
                            VStack(alignment: .leading) {
                                HStack {
                                    Text(verbatim: (job.folder as NSString).lastPathComponent).bold().help(job.folder)
                                    Text(verbatim: job.plan.branch).lineLimit(1)
                                    Spacer()
                                    if let url = job.url { Link("Open", destination: url) }
                                    if job.completed {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                    } else if job.failure != nil {
                                        Button("Retry") { Task { await run([job]) } }
                                    }
                                    if job.commit == nil {
                                        Button("Remove") { jobs.removeAll { $0 === job } }
                                    }
                                }
                                if let review = job.review {
                                    Text(verbatim: "→ " + review.base + " · " + review.title)
                                } else { Text("Commit & Push") }
                                if let commit = job.commit {
                                    Text(verbatim: String(commit.prefix(12)) + (job.pushed ? " ↑ ✓" : " ↑ …"))
                                }
                                if let failure = job.failure {
                                    Text(verbatim: failure).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                                }
                            }.font(.callout)
                        }
                    }
                }
                if let state, !jobs.contains(where: { $0.folder == folder }) {
                    Section {
                        LabeledContent("Accepted") {
                            Text(state.staged.isEmpty ? String(localized: "Nothing yet — accept changes in Changes") : state.staged.joined(separator: "\n"))
                                .font(state.staged.isEmpty ? .caption : .code(-2))
                                .foregroundStyle(state.staged.isEmpty ? StudioColor.waiting : .secondary)
                                .lineLimit(8)
                                .multilineTextAlignment(.trailing)
                        }
                        TextField("Branch", text: $branch)
                            .font(.code())
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Commit message")
                            TextEditor(text: $message)
                                .font(.code())
                                .frame(minHeight: 104)
                                .scrollContentBackground(.hidden)
                        }
                    }
                    Section {
                        if let target, state.branch != nil {
                            let base = baseBranch.trimmingCharacters(in: .whitespaces)
                            Toggle(isOn: $opensPullRequest) {
                                switch target {
                                case .gitHub(let repository):
                                    Text("Open a pull request into \(Text(verbatim: base).monospaced()) on \(Text(verbatim: repository))")
                                case .gitLab(let project):
                                    Text("Open a merge request into \(Text(verbatim: base).monospaced()) on \(Text(verbatim: "\(project.host)/\(project.path)"))")
                                }
                            }
                            if opensPullRequest {
                                TextField("Target branch", text: $baseBranch)
                                if base == branch.trimmingCharacters(in: .whitespaces) {
                                    Text("Choose a different target branch.").foregroundStyle(StudioColor.waiting)
                                }
                                TextField("Title", text: $title)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Description")
                                    TextEditor(text: $bodyText)
                                        .frame(minHeight: 90)
                                        .scrollContentBackground(.hidden)
                                }
                                if !hasToken {
                                    if case .gitLab(let project) = target {
                                        SecureField("GitLab token", text: $gitLabToken, prompt: Text("A personal access token with the api scope"))
                                        Text("Kept in the keychain for \(project.host).")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text("Without a GitHub token in Settings → Task Sources the pull request can’t be opened; the branch is still pushed.")
                                            .font(.caption)
                                            .foregroundStyle(StudioColor.waiting)
                                    }
                                }
                            }
                        } else {
                            Text(state.branch == nil ? "The repository has no branch checked out; the branch is pushed, open its pull request yourself." : "origin isn’t on GitHub or GitLab: the branch is pushed, open its pull request yourself.")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if state == nil && errorMessage == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let message = errorMessage {
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer()
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                if marksDone && jobs.isEmpty {
                    Button("Done Without Publishing") {
                        workspace.setStatus(.done, of: task)
                        finish()
                    }
                }
                if folders.count > 1 {
                    Button("Add to queue") { enqueue() }
                        .disabled(!canPublish || jobs.contains { $0.folder == folder })
                }
                if jobs.isEmpty {
                    Button(willOpenPullRequest ? (isGitLab ? "Commit, Push & Open MR" : "Commit, Push & Open PR") : "Commit & Push") {
                        guard jobs.isEmpty else { return }
                        enqueue()
                        if !jobs.isEmpty { Task { await run(jobs) } }
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPublish)
                } else if jobs.allSatisfy({ $0.completed }) {
                    Button("Finish") {
                        if marksDone { workspace.setStatus(.done, of: task) }
                        finish()
                    }
                } else {
                    Button("Publish queued") {
                        Task { await run(jobs.filter { !$0.completed && $0.failure == nil }) }
                    }
                    .disabled(!jobs.contains { !$0.completed && $0.failure == nil })
                }
            }
            .padding(16)
        }
        .frame(width: 640, height: 640)
        .disabled(progress != nil)
        .interactiveDismissDisabled(progress != nil)
        .task { await load() }
    }

    /// GitHub's repository first; otherwise `origin` read as a GitLab project.
    private var target: ReviewTarget? {
        if let repository = state?.gitHubRepository { return .gitHub(repository: repository) }
        return state?.gitLabProject.map(ReviewTarget.gitLab)
    }

    private var isGitLab: Bool {
        if case .gitLab? = target { true } else { false }
    }

    private var willOpenPullRequest: Bool {
        opensPullRequest && target != nil && state?.branch != nil
            && (hasToken || (isGitLab && !gitLabToken.trimmingCharacters(in: .whitespaces).isEmpty))
    }

    private var canPublish: Bool {
        guard let state, !state.staged.isEmpty else { return false }
        return !branch.trimmingCharacters(in: .whitespaces).isEmpty && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!willOpenPullRequest || (!title.trimmingCharacters(in: .whitespaces).isEmpty
                && !baseBranch.trimmingCharacters(in: .whitespaces).isEmpty
                && baseBranch.trimmingCharacters(in: .whitespaces) != branch.trimmingCharacters(in: .whitespaces)))
    }

    private func load() async {
        do {
            let state = try await workspace.publicationState(for: task, folder: folder)
            baseBranch = state.branch ?? ""
            self.state = state
            if let project = state.gitLabProject, state.gitHubRepository == nil {
                hasToken = !(((try? KeychainSecret(account: GitLabMergeRequestOpener.tokenAccount(host: project.host)).read()) ?? nil) ?? "").isEmpty
            } else {
                hasToken = !((try? workspace.vault.read(TaskSourceSync.gitHubTokenAccount)) ?? "").isEmpty
            }
            // A task already on its branch keeps it; else the project's rules name it, else its title does.
            // A `{type}` the agent didn't fill by its branch is a feature until it is changed here.
            let rules = workspace.rules
            let key = task.source.label
            if let current = state.branch, current.hasPrefix("ai/") || rules.isBranch(current, key: key, title: task.title, id: task.id) {
                branch = current
            } else {
                branch = rules.branch(key: key, title: task.title, id: task.id, type: "feat") ?? GitPublish.branchName(taskID: task.id, title: task.title)
            }
            let type = branch.split(separator: "/").first.map(String.init).flatMap { rules.branch.hasPrefix("{type}") ? $0 : nil } ?? "feat"
            let subject = rules.commitSubject(key: key, title: task.title, id: task.id, type: type, summary: task.title)
            message = GitPublish.commitMessage(title: subject ?? task.title, summary: String(task.details.prefix(600)))
            title = task.title
            bodyText = workspace.pullRequestBody(for: task, repository: state.gitHubRepository)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func enqueue() {
        guard canPublish, !jobs.contains(where: { $0.folder == folder }), let state else { return }
        errorMessage = nil

        let base = baseBranch.trimmingCharacters(in: .whitespaces)
        var review: ReviewRequest?
        if willOpenPullRequest, let target { review = ReviewRequest(target: target, title: title, body: bodyText, base: base) }
        do {
            // A GitLab token typed here is kept for its server, before anything is sent.
            if case .gitLab(let project)? = review?.target, !hasToken, !gitLabToken.trimmingCharacters(in: .whitespaces).isEmpty {
                try KeychainSecret(account: GitLabMergeRequestOpener.tokenAccount(host: project.host)).save(gitLabToken.trimmingCharacters(in: .whitespaces))
            }
            let plan = GitPublish.Plan(branch: branch.trimmingCharacters(in: .whitespaces), message: message)
            jobs.append(Publication(folder: folder, preview: state, plan: plan, review: review))
            if !gitLabToken.isEmpty && review != nil { hasToken = true }
            gitLabToken = ""
        } catch { errorMessage = error.localizedDescription }
    }

    private func run(_ batch: [Publication]) async {
        guard progress == nil, !batch.isEmpty else { return }
        defer { progress = nil }
        errorMessage = nil
        for job in batch where !job.completed {
            job.failure = nil
            progress = String(localized: "Making the branch…")
            do {
                job.url = try await workspace.publish(task, job: job) { progress = $0 }
                job.completed = true
            } catch {
                job.failure = error.localizedDescription
            }
        }
        if folders.count == 1, let job = batch.first, job.completed {
            if marksDone { workspace.setStatus(.done, of: task) }
            if let url = job.url { NSWorkspace.shared.open(url) }
            finish()
        }
    }
}
