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
    /// sandbox's private clone through sbx's `sandbox-<name>` remote (an Apple container's through a git bundle),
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

    /// Commits what is accepted to its own branch, pushes it, opens the pull request when asked, and keeps the
    /// result in the task's history.
    func publish(_ task: ProjectTask, plan: GitPublish.Plan, review: ReviewRequest?,
                 progress: @escaping @MainActor (String) -> Void) async throws -> URL? {
        guard let place = publishPlace(for: task.id) else { throw HostFailure(String(localized: "This project’s changes can’t be published from here.")) }
        // In the task's own worktree everything is the task's: all of it goes in.
        if place.ownCopy { try await GitPublish.acceptAll(in: place.folder, on: place.host) }
        let report: @Sendable (GitPublish.Step) async -> Void = { step in
            let next = switch step {
            case .branched: String(localized: "Committing…")
            case .committed: String(localized: "Pushing…")
            case .pushed: String(localized: "Opening the pull request…")
            }
            await progress(next)
        }
        let commit: String
        if let home = sandboxHome {
            // Committed in the sandbox, brought to this Mac, pushed from here: no credentials enter the sandbox.
            commit = try await GitPublish.commit(plan, in: place.folder, on: place.host, progress: report)
            if project.environment.kind == .container {
                let bundle = try await ProjectContainer(project: project).bundle(plan.branch, in: place.folder)
                defer { try? FileManager.default.removeItem(at: bundle) }
                try await GitPublish.fetch(plan.branch, fromRemote: bundle.path(percentEncoded: false), in: home.folder, on: home.host)
            } else {
                try await GitPublish.fetch(plan.branch, fromRemote: home.remote, in: home.folder, on: home.host)
            }
            try await GitPublish.push(plan.branch, in: home.folder, on: home.host)
            await report(.pushed)
        } else {
            commit = try await GitPublish.commitAndPush(plan, in: place.folder, on: place.host, progress: report)
        }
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

/// The Commit & Pull Request window: the branch, the message and the pull request, checked and changed by the
/// user before anything leaves the Mac.
struct PublishSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    /// Opened by "Done": the task is marked done once published, or without publishing.
    let marksDone: Bool
    let finish: () -> Void

    @State private var state: GitPublish.State?
    @State private var branch = ""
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
                if let state {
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
                        if let target, let base = state.branch {
                            Toggle(isOn: $opensPullRequest) {
                                switch target {
                                case .gitHub(let repository):
                                    Text("Open a pull request into \(Text(verbatim: base).monospaced()) on \(Text(verbatim: repository))")
                                case .gitLab(let project):
                                    Text("Open a merge request into \(Text(verbatim: base).monospaced()) on \(Text(verbatim: "\(project.host)/\(project.path)"))")
                                }
                            }
                            if opensPullRequest {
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
                } else if errorMessage == nil {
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
                Button("Cancel", role: .cancel, action: finish)
                    .keyboardShortcut(.cancelAction)
                if marksDone {
                    Button("Done Without Publishing") {
                        workspace.setStatus(.done, of: task)
                        finish()
                    }
                }
                Button(willOpenPullRequest ? (isGitLab ? "Commit, Push & Open MR" : "Commit, Push & Open PR") : "Commit & Push") { Task { await publish() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPublish)
            }
            .padding(16)
        }
        .frame(width: 640, height: 640)
        .disabled(progress != nil)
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
            && (!willOpenPullRequest || !title.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private func load() async {
        guard let place = workspace.publishPlace(for: task.id) else {
            errorMessage = String(localized: "The project has no repository.")
            return
        }
        do {
            // The task's own worktree holds only its work: all of it is what goes in.
            if place.ownCopy { try await GitPublish.acceptAll(in: place.folder, on: place.host) }
            var state = try await GitPublish.state(of: place.folder, on: place.host)
            // A sandbox's clone has no GitHub remote of its own; the Mac's repository says where it goes.
            if let home = workspace.sandboxHome {
                let mac = try await GitPublish.state(of: home.folder, on: home.host)
                state.gitHubRepository = mac.gitHubRepository
                state.gitLabProject = mac.gitLabProject
            }
            self.state = state
            if let project = state.gitLabProject, state.gitHubRepository == nil {
                hasToken = !(((try? KeychainSecret(account: GitLabMergeRequestOpener.tokenAccount(host: project.host)).read()) ?? nil) ?? "").isEmpty
            } else {
                hasToken = !((try? workspace.vault.read(TaskSourceSync.gitHubTokenAccount)) ?? "").isEmpty
            }
            // A task already on its branch keeps it; else the project's rules name it, else its title does.
            // A `{type}` the agent didn't fill by its branch is a feature until it is changed here.
            let rules = workspace.project.rules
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

    private func publish() async {
        guard let state else { return }
        errorMessage = nil
        progress = String(localized: "Making the branch…")
        defer { progress = nil }
        // Into the branch it started from, unless that is the task's own branch.
        let base = state.branch.flatMap { $0 == branch ? nil : $0 }
        var review: ReviewRequest?
        if willOpenPullRequest, let target, let base { review = ReviewRequest(target: target, title: title, body: bodyText, base: base) }
        do {
            // A GitLab token typed here is kept for its server, before anything is sent.
            if case .gitLab(let project)? = target, !hasToken, !gitLabToken.trimmingCharacters(in: .whitespaces).isEmpty {
                try KeychainSecret(account: GitLabMergeRequestOpener.tokenAccount(host: project.host)).save(gitLabToken.trimmingCharacters(in: .whitespaces))
            }
            let url = try await workspace.publish(task, plan: GitPublish.Plan(branch: branch.trimmingCharacters(in: .whitespaces), message: message),
                                                  review: review) { progress = $0 }
            if marksDone { workspace.setStatus(.done, of: task) }
            if let url { NSWorkspace.shared.open(url) }
            finish()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
