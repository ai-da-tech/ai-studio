import AgentKit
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
                Divider()
                Button("Linear Issues") { add(.linear(team: "")) }
                Button("Jira Issues") { add(.jira(site: "", email: "", jql: "")) }
            } label: {
                Label("Add Source", systemImage: "plus")
            }
            .fixedSize()
        } header: {
            Text("Task Sources")
        } footer: {
            Text("Checked every five minutes while the project is open. GitHub and Linear keys go in Settings → Task Sources.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func add(_ kind: TaskSourceConfig.Kind) {
        draft.taskSources.append(TaskSourceConfig(kind: kind))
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
            }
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
            AtlassianMCPStatus(purpose: "issues are read through it")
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
        }
    }

    private var symbol: String {
        switch source.kind {
        case .githubIssues, .linear, .jira: "exclamationmark.circle"
        case .githubPullRequests: "arrow.triangle.pull"
        case .githubFailingCI: "xmark.octagon"
        }
    }

    private var assigneeTitle: LocalizedStringKey {
        switch source.kind {
        case .githubPullRequests(_, .review): "Reviewer"
        case .githubPullRequests(_, .changes): "Author"
        default: "Assignee"
        }
    }

    private var assigneePrompt: LocalizedStringKey {
        if case .linear = source.kind { return "me, an email or none; anyone’s when empty" }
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
        }
    }

    private var hasJiraToken: Bool {
        guard case .jira(let site, let email, _) = source.kind, !site.isEmpty, !email.isEmpty else { return false }
        return ((try? KeychainSecret(account: TaskSourceSync.jiraTokenAccount(site: site, email: email)).read()) ?? nil)?.isEmpty == false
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
                    Button("Check Now") { workspace.syncSources() }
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
                            .font(.caption.monospaced())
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

/// The keys task sources read trackers with, kept in the keychain: GitHub's token and Linear's API key.
/// Jira's tokens go with each source, since they belong to a site and an account.
struct TaskSourceSettings: View {
    var body: some View {
        Form {
            KeychainField(
                title: "GitHub", account: TaskSourceSync.gitHubTokenAccount,
                prompt: "A fine-grained token that can read issues, pull requests and Actions",
                note: "Public repositories work without one, at a lower rate."
            )
            KeychainField(
                title: "Linear", account: TaskSourceSync.linearKeyAccount,
                prompt: "A personal API key, from Settings → Security & access",
                note: "Needed for Linear sources."
            )
        }
        .formStyle(.grouped)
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
        .onAppear { isSaved = ((try? KeychainSecret(account: account).read()) ?? nil)?.isEmpty == false }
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
