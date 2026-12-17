import AgentKit
import Environments
import Secrets
import Store
import StudioArt
import SwiftUI
import TaskSources

/// The project's task sources: GitHub issues, pull requests and failing CI, Linear and Jira — their open
/// items become tasks, queued for the user or given straight to an agent.
struct TaskSourcesSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section {
            if draft.taskSources.isEmpty {
                Text("No task sources. Issues, pull requests and failing CI can become tasks here, kept in step as they change.")
                    .foregroundStyle(.secondary)
            }
            ForEach($draft.taskSources) { $source in
                TaskSourceRow(source: $source, agentIDs: draft.chosenAgentIDs, mcpServers: draft.mcpServers) {
                    draft.taskSources.removeAll { $0.id == source.id }
                }
            }
            Menu {
                Button("GitHub Issues") { add(.githubIssues(repository: suggestedRepository)) }
                Button("GitHub Pull Requests to Review") { add(.githubPullRequests(repository: suggestedRepository, waitingFor: .review)) }
                Button("GitHub Pull Requests with Changes Asked") { add(.githubPullRequests(repository: suggestedRepository, waitingFor: .changes)) }
                Button("Failing GitHub Actions") { add(.githubFailingCI(repository: suggestedRepository, branch: "")) }
                Button("GitHub Project Board") { add(.githubProject(owner: suggestedRepository.split(separator: "/").first.map(String.init) ?? "", number: 1)) }
                Divider()
                Button("Linear Issues") { add(.linear(team: "")) }
                Button("Jira Issues") { add(.jira(site: "", email: "", jql: "")) }
                Divider()
                Button("GitLab Issues") { add(.gitlabIssues(server: suggestedGitLab.server, project: suggestedGitLab.project)) }
                Button("GitLab Merge Requests to Review") { add(.gitlabMergeRequests(server: suggestedGitLab.server, project: suggestedGitLab.project)) }
                Divider()
                Button("YouTrack Issues") { add(.youTrack(server: "", query: "")) }
                Button("OpenProject Work Packages") { add(.openProject(server: "", project: "")) }
                Button("Redmine Issues") { add(.redmine(server: "", project: "")) }
            } label: {
                Label("Add Source", systemImage: "plus")
            }
            .fixedSize()
        } header: {
            Text("Task Sources")
        } footer: {
            Text("Checked every five minutes while the project is open.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        // The account keys the project's sources read with, here beside them; one key serves every project.
        if draft.taskSources.contains(where: \.isGitHub) {
            KeychainField(
                title: "GitHub Token", account: TaskSourceSync.gitHubTokenAccount,
                prompt: "A fine-grained token that can read issues, pull requests and Actions",
                note: "Public repositories work without one, at a lower rate. Every project uses the same token."
            )
        }
        if draft.taskSources.contains(where: \.isLinear) {
            KeychainField(
                title: "Linear Key", account: TaskSourceSync.linearKeyAccount,
                prompt: "A personal API key, from Settings → Security & access",
                note: "Needed for Linear sources. Every project uses the same key."
            )
        }
    }

    private func add(_ kind: TaskSourceConfig.Kind) {
        draft.taskSources.append(TaskSourceConfig(kind: kind))
    }

    /// The project's first repository on a GitLab server, from its clone URL; gitlab.com otherwise.
    private var suggestedGitLab: (server: String, project: String) {
        for repository in draft.repositories {
            if case .repository(let url) = repository.source, let found = GitPublish.gitLabProject(fromRemote: url) {
                return (found.server.absoluteString, found.path)
            }
        }
        return ("https://gitlab.com", "")
    }

    /// The project's first repository on GitHub.
    private var suggestedRepository: String {
        draft.repositories.compactMap { repository -> String? in
            if case .repository(let url) = repository.source { return TaskSourceConfig.gitHubRepository(from: url) }
            return nil
        }.first ?? ""
    }
}

private struct TaskSourceRow: View {
    @Binding var source: TaskSourceConfig
    let agentIDs: [String]
    /// The project's MCP servers, whose Atlassian one may hold this account's token.
    let mcpServers: [MCPServerConfig]
    let remove: () -> Void
    @State private var jiraToken = ""
    @State private var jiraTokenNote: String?
    @State private var gitLabToken = ""
    @State private var gitLabTokenNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(isOn: $source.isEnabled) {
                    Label { Text(kindTitle) } icon: { Image(systemName: symbol) }
                }
                Spacer()
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove this source")
            }
            fields
            if source.takesFilters {
                TextField("Labels", text: labels, prompt: Text("All of them, comma-separated; any when empty"))
                TextField(assigneeTitle, text: assignee, prompt: Text(assigneePrompt))
            }
            if source.answersBack {
                ReportsBackToggle(sourceID: source.id)
                TrackerSyncControls(source: source)
            }
            Picker("Check", selection: refresh) {
                ForEach(TaskSourceConfig.refreshChoices, id: \.self) { seconds in
                    Text(Self.every(seconds)).tag(seconds)
                }
            }
            .help("How often the tracker is read; never more often than every 30 seconds.")
            Picker("New tasks", selection: $source.handTo) {
                Text("Wait for me").tag(String?.none)
                ForEach(agentIDs, id: \.self) { id in
                    Text(verbatim: "@\(id)").tag(Optional(id))
                }
            }
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(StudioColor.waiting)
            }
        }
        .padding(.vertical, 4)
    }

    private var refresh: Binding<Int> {
        Binding(get: { source.refreshInterval }, set: { source.refreshSeconds = $0 })
    }

    static func every(_ seconds: Int) -> String {
        seconds < 60 ? String(localized: "Every \(seconds) seconds")
            : seconds < 3600 ? String(localized: "Every \(seconds / 60) min") : String(localized: "Every hour")
    }

    @ViewBuilder private var fields: some View {
        switch source.kind {
        case .githubIssues(let repository):
            TextField("Repository", text: text(repository, { .githubIssues(repository: Self.repository($0)) }), prompt: Text(verbatim: "owner/repo"))
        case .githubPullRequests(let repository, let wait):
            TextField("Repository", text: text(repository, { .githubPullRequests(repository: Self.repository($0), waitingFor: wait) }), prompt: Text(verbatim: "owner/repo"))
        case .githubFailingCI(let repository, let branch):
            TextField("Repository", text: text(repository, { .githubFailingCI(repository: Self.repository($0), branch: branch) }), prompt: Text(verbatim: "owner/repo"))
            TextField("Branch", text: text(branch, { .githubFailingCI(repository: repository, branch: $0.trimmingCharacters(in: .whitespaces)) }), prompt: Text("The default branch when empty"))
        case .linear(let team):
            TextField("Team", text: text(team, { .linear(team: $0.trimmingCharacters(in: .whitespaces).uppercased()) }), prompt: Text("Its key, such as ENG"))
        case .jira(let site, let email, let jql):
            TextField("Site", text: text(site, { .jira(site: $0.trimmingCharacters(in: .whitespaces), email: email, jql: jql) }), prompt: Text(verbatim: "https://acme.atlassian.net"))
            TextField("Email", text: text(email, { .jira(site: site, email: $0.trimmingCharacters(in: .whitespaces), jql: jql) }), prompt: Text("The account the token belongs to"))
            TextField("JQL", text: text(jql, { .jira(site: site, email: email, jql: $0) }), prompt: Text(verbatim: "project = OPS AND labels = ai"))
            HStack {
                SecureField("API token", text: $jiraToken, prompt: Text(hasJiraToken ? "Saved in the keychain" : "From id.atlassian.com → Security → API tokens"))
                Button("Save Token", action: saveJiraToken)
                    .disabled(jiraToken.isEmpty || site.isEmpty || email.isEmpty)
            }
            if !hasJiraToken, let shared = AtlassianSetup.jiraToken(in: mcpServers, site: site, email: email) {
                Button("Use the Atlassian MCP Server’s Token") {
                    jiraToken = shared
                    saveJiraToken()
                }
            }
            if let jiraTokenNote {
                Text(verbatim: jiraTokenNote).font(.caption).foregroundStyle(.secondary)
            }
            MCPProgramStatus(setup: .atlassian, purpose: "issues are read through it")
        case .gitlabIssues(let server, let project):
            gitLabFields(server: server, project: project) { .gitlabIssues(server: $0, project: $1) }
        case .gitlabMergeRequests(let server, let project):
            gitLabFields(server: server, project: project) { .gitlabMergeRequests(server: $0, project: $1) }
        case .githubProject(let owner, let number):
            TextField("Owner", text: text(owner, { .githubProject(owner: $0.trimmingCharacters(in: CharacterSet(charactersIn: "@/ ")), number: number) }), prompt: Text("An organization or a user"))
            TextField("Project number", text: text(number > 0 ? String(number) : "", { .githubProject(owner: owner, number: Int($0.filter(\.isNumber)) ?? 0) }), prompt: Text(verbatim: "1"))
            Text("Its items' Status column is the task's state; the GitHub token needs read:project, or project to move them.")
                .font(.caption).foregroundStyle(.secondary)
        case .youTrack(let server, let query):
            TextField("Server", text: text(server, { .youTrack(server: $0.trimmingCharacters(in: .whitespaces), query: query) }), prompt: Text(verbatim: "https://acme.youtrack.cloud"))
            TextField("Query", text: text(query, { .youTrack(server: server, query: $0) }), prompt: Text(verbatim: "project: OPS for: me"))
            serverKey(server: server, account: TaskSourceSync.youTrackTokenAccount(server: server), prompt: "A permanent token, from Profile → Account Security")
        case .openProject(let server, let project):
            TextField("Server", text: text(server, { .openProject(server: $0.trimmingCharacters(in: .whitespaces), project: project) }), prompt: Text(verbatim: "https://acme.openproject.com"))
            TextField("Project", text: text(project, { .openProject(server: server, project: $0.trimmingCharacters(in: .whitespaces)) }), prompt: Text("Its identifier; every project when empty"))
            serverKey(server: server, account: TaskSourceSync.openProjectKeyAccount(server: server), prompt: "An API key, from My account → Access tokens")
        case .redmine(let server, let project):
            TextField("Server", text: text(server, { .redmine(server: $0.trimmingCharacters(in: .whitespaces), project: project) }), prompt: Text(verbatim: "https://redmine.example.com"))
            TextField("Project", text: text(project, { .redmine(server: server, project: $0.trimmingCharacters(in: .whitespaces)) }), prompt: Text("Its identifier; every project when empty"))
            serverKey(server: server, account: TaskSourceSync.redmineKeyAccount(server: server), prompt: "The API access key, from My account")
        }
    }

    private var kindTitle: LocalizedStringKey {
        switch source.kind {
        case .githubIssues: "GitHub Issues"
        case .githubPullRequests(_, .review): "GitHub Pull Requests to Review"
        case .githubPullRequests(_, .changes): "GitHub Pull Requests with Changes Asked"
        case .githubFailingCI: "Failing GitHub Actions"
        case .linear: "Linear Issues"
        case .jira: "Jira Issues"
        case .gitlabIssues: "GitLab Issues"
        case .gitlabMergeRequests: "GitLab Merge Requests to Review"
        case .githubProject: "GitHub Project Board"
        case .youTrack: "YouTrack Issues"
        case .openProject: "OpenProject Work Packages"
        case .redmine: "Redmine Issues"
        }
    }

    private var symbol: String {
        switch source.kind {
        case .githubIssues, .linear, .jira, .gitlabIssues, .youTrack, .openProject, .redmine: "exclamationmark.circle"
        case .githubProject: "rectangle.split.3x1"
        case .githubPullRequests, .gitlabMergeRequests: "arrow.triangle.pull"
        case .githubFailingCI: "xmark.octagon"
        }
    }

    private var assigneeTitle: LocalizedStringKey {
        switch source.kind {
        case .githubPullRequests(_, .review): "Reviewer"
        case .githubPullRequests(_, .changes): "Author"
        case .gitlabMergeRequests: "Reviewer"
        default: "Assignee"
        }
    }

    private var assigneePrompt: LocalizedStringKey {
        if case .linear = source.kind { return "me, an email or none; anyone’s when empty" }
        switch source.kind {
        case .gitlabIssues, .gitlabMergeRequests: return "A GitLab username, or none; anyone’s when empty"
        case .openProject, .redmine: return "me, a user's number, or none; anyone’s when empty"
        default: break
        }
        return "A GitHub login, or none; anyone’s when empty"
    }

    private var problem: LocalizedStringKey? {
        switch source.kind {
        case .githubIssues(let repository), .githubPullRequests(let repository, _), .githubFailingCI(let repository, _):
            let parts = repository.split(separator: "/")
            return parts.count == 2 && !repository.contains(" ") ? nil : "Write the repository as owner/repo."
        case .linear(let team):
            return team.isEmpty ? "Write the team’s key." : nil
        case .jira(let site, let email, _):
            if site.isEmpty || email.isEmpty { return "Write the Jira site and the account’s email." }
            return hasJiraToken ? nil : "Save the account’s API token."
        case .gitlabIssues(let server, let project), .gitlabMergeRequests(let server, let project):
            return server.isEmpty || project.split(separator: "/").count < 2 ? "Write the server and the project as group/app." : nil
        case .githubProject(let owner, let number):
            return owner.isEmpty || number < 1 ? "Write the board's owner and its number, from its address." : nil
        case .youTrack(let server, _), .openProject(let server, _), .redmine(let server, _):
            return URL(string: server)?.host() == nil ? "Write the server's address." : nil
        }
    }

    private var hasJiraToken: Bool {
        guard case .jira(let site, let email, _) = source.kind, !site.isEmpty, !email.isEmpty else { return false }
        return KeychainSecret(account: TaskSourceSync.jiraTokenAccount(site: site, email: email)).isSavedForView == true
    }

    /// The key of a YouTrack, OpenProject or Redmine server, one for every project reading from it.
    @ViewBuilder private func serverKey(server: String, account: String, prompt: LocalizedStringKey) -> some View {
        let saved = KeychainSecret(account: account).isSavedForView == true
        HStack {
            SecureField("Token", text: $gitLabToken, prompt: Text(saved ? "Saved in the keychain" : prompt))
            Button("Save Token") { saveKey(account: account) }
                .disabled(gitLabToken.isEmpty || server.isEmpty)
        }
        if let gitLabTokenNote {
            Text(verbatim: gitLabTokenNote).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func saveKey(account: String) {
        do {
            try KeychainSecret(account: account).save(gitLabToken.trimmingCharacters(in: .whitespacesAndNewlines))
            gitLabToken = ""
            gitLabTokenNote = String(localized: "Saved.")
        } catch {
            gitLabTokenNote = error.localizedDescription
        }
    }

    /// A GitLab source's server, project and the server's token.
    @ViewBuilder private func gitLabFields(server: String, project: String, _ make: @escaping (String, String) -> TaskSourceConfig.Kind) -> some View {
        TextField("Server", text: text(server, { make($0.trimmingCharacters(in: .whitespaces), project) }), prompt: Text(verbatim: "https://gitlab.com"))
        TextField("Project", text: text(project, { make(server, Self.gitLabPath($0)) }), prompt: Text(verbatim: "group/app"))
        HStack {
            SecureField("Token", text: $gitLabToken, prompt: Text(hasGitLabToken ? "Saved in the keychain" : "A personal access token: read_api, or api to answer back"))
            Button("Save Token") { saveGitLabToken(server: server) }
                .disabled(gitLabToken.isEmpty || server.isEmpty)
        }
        if let gitLabTokenNote {
            Text(verbatim: gitLabTokenNote).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var hasGitLabToken: Bool {
        switch source.kind {
        case .gitlabIssues(let server, _), .gitlabMergeRequests(let server, _):
            return KeychainSecret(account: TaskSourceSync.gitLabTokenAccount(server: server)).isSavedForView == true
        default:
            return false
        }
    }

    private func saveGitLabToken(server: String) {
        do {
            try KeychainSecret(account: TaskSourceSync.gitLabTokenAccount(server: server)).save(gitLabToken.trimmingCharacters(in: .whitespacesAndNewlines))
            gitLabToken = ""
            gitLabTokenNote = String(localized: "Saved.")
        } catch {
            gitLabTokenNote = error.localizedDescription
        }
    }

    /// `group/app`, also from a pasted GitLab address.
    private static func gitLabPath(_ text: String) -> String {
        GitPublish.gitLabProject(fromRemote: text)?.path ?? text.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    private func saveJiraToken() {
        guard case .jira(let site, let email, _) = source.kind else { return }
        do {
            try KeychainSecret(account: TaskSourceSync.jiraTokenAccount(site: site, email: email)).save(jiraToken.trimmingCharacters(in: .whitespacesAndNewlines))
            jiraToken = ""
            jiraTokenNote = String(localized: "Saved.")
        } catch {
            jiraTokenNote = error.localizedDescription
        }
    }

    /// A field over one value of the kind, which `make` puts back.
    private func text(_ value: String, _ make: @escaping (String) -> TaskSourceConfig.Kind) -> Binding<String> {
        Binding(get: { value }, set: { source.kind = make($0) })
    }

    /// `owner/repo`, also from a pasted GitHub address.
    private static func repository(_ text: String) -> String {
        TaskSourceConfig.gitHubRepository(from: text) ?? text.trimmingCharacters(in: .whitespaces)
    }

    private var labels: Binding<String> {
        Binding(
            get: { source.labels.joined(separator: ", ") },
            set: { source.labels = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        )
    }

    private var assignee: Binding<String> {
        Binding(
            get: { source.assignee ?? "" },
            set: { let login = $0.trimmingCharacters(in: .whitespaces).trimmingPrefix("@"); source.assignee = login.isEmpty ? nil : String(login) }
        )
    }
}

/// The project's task sources on its page: each with how its last read went, and a button to read them now.
struct TaskSourcesStatus: View {
    let workspace: TaskWorkspace

    var body: some View {
        let sources = workspace.project.taskSources
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Task sources")
                    .font(.headline)
                Spacer()
                if workspace.isSyncing {
                    ProgressView().controlSize(.mini)
                } else if let last = workspace.lastSync {
                    Text("Checked \(last, format: .relative(presentation: .named))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if sources.contains(where: \.isEnabled) {
                    Button("Check Now") { workspace.syncSources(now: true) }
                        .help("Refresh sources and restore deleted cards for open items that still match their filters.")
                        .controlSize(.small)
                        .disabled(workspace.isSyncing)
                }
            }
            if sources.isEmpty {
                Text("None. Issues, pull requests and failing CI can become tasks: add a source in Edit Project…")
                    .foregroundStyle(.secondary)
            }
            ForEach(sources) { source in
                VStack(alignment: .leading, spacing: 3) {
                    // The name gets the whole width; who its tasks go to sits under it.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        mark(for: source)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: source.title)
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text(source.handTo.map { String(localized: "To @\($0)") } ?? String(localized: "Queued for you"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .help(Text(verbatim: source.title))
                    if let error = workspace.sourceErrors[source.id] {
                        Text(verbatim: error)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(4)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(source.isEnabled ? 1 : 0.55)
            }
        }
    }

    @ViewBuilder private func mark(for source: TaskSourceConfig) -> some View {
        if !source.isEnabled {
            Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 8, height: 8)
        } else if workspace.sourceErrors[source.id] != nil {
            Circle().fill(StudioColor.failure).frame(width: 8, height: 8)
        } else {
            Circle().fill(workspace.lastSync == nil ? Color.secondary : StudioColor.success).frame(width: 8, height: 8)
        }
    }
}

/// A secret typed in, saved to the keychain under `account`, and removable.
private struct KeychainField: View {
    let title: LocalizedStringKey
    let account: String
    let prompt: LocalizedStringKey
    let note: LocalizedStringKey
    @State private var value = ""
    @State private var isSaved = false
    @State private var status: String?

    var body: some View {
        Section {
            SecureField("Token", text: $value, prompt: Text(isSaved ? "Saved in the keychain" : prompt))
                .onSubmit(save)
            HStack {
                Button("Save Token", action: save)
                    .disabled(value.isEmpty)
                if isSaved {
                    Button("Remove Token", role: .destructive, action: remove)
                }
                Spacer()
                if let status {
                    Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(title)
        } footer: {
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { isSaved = KeychainSecret(account: account).isSavedForView == true }
        .onChange(of: SecretPresence.shared.loaded) { isSaved = KeychainSecret(account: account).isSavedForView == true }
    }

    private func save() {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainSecret(account: account).save(trimmed)
            value = ""
            isSaved = true
            status = String(localized: "Saved.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try KeychainSecret(account: account).delete()
            isSaved = false
            status = String(localized: "Removed.")
        } catch {
            status = error.localizedDescription
        }
    }
}

private extension TaskSourceConfig {
    /// Every source but failing CI has items to answer.
    var answersBack: Bool {
        if case .githubFailingCI = kind { return false }
        return true
    }
}

/// "Report back when a task is done" for one source, kept in user defaults.
private struct ReportsBackToggle: View {
    let sourceID: UUID
    @State private var isOn: Bool

    init(sourceID: UUID) {
        self.sourceID = sourceID
        _isOn = State(initialValue: ReportsBack.isOn(for: sourceID))
    }

    var body: some View {
        Toggle("Report back when a task is done", isOn: $isOn)
            .help("“Done” first offers a comment with how it ended, and closing or moving the item; nothing is sent until you confirm.")
            .onChange(of: isOn) { _, on in ReportsBack.set(on, for: sourceID) }
    }
}

/// Two-way sync for one source, kept in user defaults: a task's status moves its item along (its comments come
/// into the task's history whether or not this is on). Linear and Jira name their states; GitHub and GitLab only close and reopen.
private struct TrackerSyncControls: View {
    let source: TaskSourceConfig
    @State private var settings: TrackerSyncSettings

    init(source: TaskSourceConfig) {
        self.source = source
        _settings = State(initialValue: TrackerSyncSettings.load(for: source.id))
    }

    private var namesStates: Bool {
        switch source.kind {
        case .linear, .jira, .githubProject, .youTrack, .openProject, .redmine, .gitlabIssues: true
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Move the item with the task’s status", isOn: $settings.isOn)
                .help("A task’s status moves its item in the tracker, and for Jira the item’s status moves the task: closed there is Done, reopened or given back to you is Queued. Off, Jira changes no task’s status. The item’s comments come into the task’s history either way; agents’ answers go to the tracker only through Report to the Tracker.")
            if settings.isOn {
                Picker("Move it once the status holds", selection: $settings.settle) {
                    ForEach(TrackerSyncSettings.settleChoices, id: \.self) { seconds in
                        Text(seconds < 60 ? String(localized: "\(seconds) seconds") : String(localized: "\(seconds / 60) min")).tag(seconds)
                    }
                }
                .help("An agent’s turn moves its task to running and to review each time; a status is sent only after it held this long, so the tracker’s history and its watchers aren’t flooded.")
            }
            if settings.isOn, namesStates {
                DisclosureGroup("States in the tracker") {
                    ForEach(TrackerSyncSettings.statuses, id: \.self) { status in
                        TextField(status.title, text: state(for: status), prompt: Text("Not moved"))
                    }
                    Text("The item moves only to a state named here; a status left empty doesn’t move it. Coming back, an empty one is recognised by the state’s name.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
        .onChange(of: settings) { _, settings in settings.save(for: source.id) }
    }

    private func state(for status: TaskStatus) -> Binding<String> {
        Binding {
            settings.states[status] ?? ""
        } set: { name in
            let name = name.trimmingCharacters(in: .whitespaces)
            settings.states[status] = name.isEmpty ? nil : name
        }
    }
}

private extension TaskSourceConfig {
    var isGitHub: Bool {
        switch kind {
        case .githubIssues, .githubPullRequests, .githubFailingCI, .githubProject: true
        default: false
        }
    }

    var isLinear: Bool {
        if case .linear = kind { return true }
        return false
    }
}

/// New Project's integrations at a glance: the GitHub and GitLab projects its repositories come from — their clone
/// URLs, or the `origin` of folders on this Mac — each with its issues, reviews and failing CI one click from
/// becoming the project's task sources.
struct FoundIntegrationsSection: View {
    @Bindable var draft: ProjectDraft

    /// Read as the section is drawn: read in the background, the list came a moment later and pushed down what was
    /// already on.
    private var remotes: [String] { Self.remotes(of: draft.repositories) }

    private struct GitLabPlace: Hashable {
        let server: String
        let project: String
    }

    private var gitHub: [String] {
        var seen = Set<String>()
        return remotes.compactMap(TaskSourceConfig.gitHubRepository(from:)).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var gitLab: [GitLabPlace] {
        var seen = Set<GitLabPlace>()
        return remotes.compactMap { GitPublish.gitLabProject(fromRemote: $0) }
            .map { GitLabPlace(server: $0.server.absoluteString, project: $0.path) }
            .filter { seen.insert($0).inserted }
    }

    var body: some View {
        Section {
            if gitHub.isEmpty && gitLab.isEmpty {
                Text("No GitHub or GitLab remote in the repositories. Jira, Linear and the rest are added below.")
                    .foregroundStyle(.secondary)
            }
            ForEach(gitHub, id: \.self) { repository in
                Label { Text(verbatim: "GitHub · \(repository)") } icon: { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                    .font(.callout.weight(.semibold))
                toggle("Issues", .githubIssues(repository: repository))
                toggle("Pull requests to review", .githubPullRequests(repository: repository, waitingFor: .review))
                toggle("Pull requests with changes asked", .githubPullRequests(repository: repository, waitingFor: .changes))
                toggle("Failing GitHub Actions", .githubFailingCI(repository: repository, branch: ""))
            }
            ForEach(gitLab, id: \.self) { place in
                Label { Text(verbatim: "GitLab · \(place.project)") } icon: { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                    .font(.callout.weight(.semibold))
                toggle("Issues", .gitlabIssues(server: place.server, project: place.project))
                toggle("Merge requests to review", .gitlabMergeRequests(server: place.server, project: place.project))
            }
        } header: {
            Text("Found in the Repositories")
        } footer: {
            Text("What is turned on becomes tasks on the Kanban, kept in step as it changes. The tokens go below.")
        }
    }

    private func toggle(_ title: LocalizedStringKey, _ kind: TaskSourceConfig.Kind) -> some View {
        Toggle(title, isOn: Binding(
            get: { draft.taskSources.contains { $0.kind == kind } },
            set: { on in
                if on {
                    if !draft.taskSources.contains(where: { $0.kind == kind }) { draft.taskSources.append(TaskSourceConfig(kind: kind)) }
                } else {
                    draft.taskSources.removeAll { $0.kind == kind }
                }
            }
        ))
        .padding(.leading, 22)
    }

    /// The clone URLs, and the `origin` of folders on this Mac from their git config; nothing is changed.
    private static func remotes(of repositories: [ProjectRepository]) -> [String] {
        repositories.compactMap { repository -> String? in
            switch repository.source {
            case .repository(let url): url
            case .folder(let path): origin(of: path)
            }
        }
    }

    /// Each folder's `origin`, kept: the section is drawn again with every toggle.
    @MainActor private static var origins: [String: String?] = [:]

    @MainActor private static func origin(of path: String) -> String? {
        if let known = origins[path] { return known }
        let found = GitConfig.origin(of: URL(filePath: path))
        origins[path] = found
        return found
    }
}

/// A repository's `origin` as its config has it, read without running git: `.git` is a folder, or a file naming
/// the folder of a worktree or submodule, whose `commondir` leads to the shared config.
enum GitConfig {
    static func origin(of folder: URL) -> String? {
        let dotGit = folder.appending(path: ".git")
        var gitDir = dotGit
        if let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") {
            let named = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDir = named.hasPrefix("/") ? URL(filePath: named) : folder.appending(path: named)
            if let common = try? String(contentsOf: gitDir.appending(path: "commondir"), encoding: .utf8) {
                let path = common.trimmingCharacters(in: .whitespacesAndNewlines)
                gitDir = path.hasPrefix("/") ? URL(filePath: path) : gitDir.appending(path: path)
            }
        }
        guard let config = try? String(contentsOf: gitDir.appending(path: "config"), encoding: .utf8) else { return nil }
        return url(ofRemote: "origin", in: config)
    }

    /// The `url` of `[remote "<name>"]` in a git config.
    static func url(ofRemote name: String, in config: String) -> String? {
        var inside = false
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inside = line.replacingOccurrences(of: " ", with: "") == "[remote\"\(name)\"]"
            } else if inside, line.hasPrefix("url") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "url" {
                    let url = parts[1].trimmingCharacters(in: .whitespaces)
                    return url.isEmpty ? nil : url
                }
            }
        }
        return nil
    }
}
