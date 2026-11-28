import AgentKit
import Secrets
import Store
import StudioArt
import SwiftUI
import TaskSources

/// The project's task sources: GitHub repositories whose open issues, filtered by labels and assignee,
/// become tasks — queued for the user or given straight to an agent.
struct TaskSourcesSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section {
            if draft.taskSources.isEmpty {
                Text("No task sources. GitHub issues can become tasks here, kept in step as they change.")
                    .foregroundStyle(.secondary)
            }
            ForEach($draft.taskSources) { $source in
                TaskSourceRow(source: $source, agentIDs: draft.chosenAgentIDs) {
                    draft.taskSources.removeAll { $0.id == source.id }
                }
            }
            Button {
                draft.taskSources.append(TaskSourceConfig(kind: .githubIssues(repository: suggestedRepository)))
            } label: {
                Label("Add GitHub Issues", systemImage: "plus")
            }
        } header: {
            Text("Task Sources")
        } footer: {
            Text("Checked every five minutes while the project is open. Private repositories need a GitHub token in Settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The first repository on GitHub that has no source yet.
    private var suggestedRepository: String {
        let taken = Set(draft.taskSources.map { source in
            if case .githubIssues(let repository) = source.kind { repository } else { "" }
        })
        return draft.repositories.compactMap { repository -> String? in
            if case .repository(let url) = repository.source { return TaskSourceConfig.gitHubRepository(from: url) }
            return nil
        }.first { !taken.contains($0) } ?? ""
    }
}

private struct TaskSourceRow: View {
    @Binding var source: TaskSourceConfig
    let agentIDs: [String]
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(isOn: $source.isEnabled) {
                    Label("GitHub Issues", systemImage: "exclamationmark.circle")
                }
                Spacer()
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove this source")
            }
            TextField("Repository", text: repository, prompt: Text(verbatim: "owner/repo"))
            TextField("Labels", text: labels, prompt: Text("All of them, comma-separated; any issue when empty"))
            TextField("Assignee", text: assignee, prompt: Text("A GitHub login, or none; anyone’s when empty"))
            Picker("New tasks", selection: $source.handTo) {
                Text("Wait for me").tag(String?.none)
                ForEach(agentIDs, id: \.self) { id in
                    Text(verbatim: "@\(id)").tag(Optional(id))
                }
            }
            if !isValid {
                Text("Write the repository as owner/repo.")
                    .font(.caption)
                    .foregroundStyle(StudioColor.waiting)
            }
        }
        .padding(.vertical, 4)
    }

    private var isValid: Bool {
        guard case .githubIssues(let repository) = source.kind else { return true }
        let parts = repository.split(separator: "/")
        return parts.count == 2 && !repository.contains(" ")
    }

    private var repository: Binding<String> {
        Binding(
            get: { if case .githubIssues(let repository) = source.kind { repository } else { "" } },
            set: { source.kind = .githubIssues(repository: TaskSourceConfig.gitHubRepository(from: $0) ?? $0.trimmingCharacters(in: .whitespaces)) }
        )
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
                Text("None. GitHub issues can become tasks: add a source in Edit Project…")
                    .foregroundStyle(.secondary)
            }
            ForEach(sources) { source in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        mark(for: source)
                        Text(verbatim: source.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(source.handTo.map { String(localized: "To @\($0)") } ?? String(localized: "Queued for you"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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

/// The GitHub token task sources read issues with, kept in the keychain.
struct GitHubSettings: View {
    @State private var token = ""
    @State private var hasToken = false
    @State private var status: String?
    private let keychain = KeychainSecret(account: TaskSourceSync.gitHubTokenAccount)

    var body: some View {
        Form {
            Section {
                SecureField("Token", text: $token, prompt: Text(hasToken ? "Saved in the keychain" : "A fine-grained token that can read issues"))
                    .onSubmit(save)
                HStack {
                    Button("Save Token", action: save)
                        .disabled(token.isEmpty)
                    if hasToken {
                        Button("Remove Token", role: .destructive, action: remove)
                    }
                    Spacer()
                    if let status {
                        Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Task sources read GitHub issues with it. Public repositories work without one, at a lower rate.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { hasToken = ((try? keychain.read()) ?? nil)?.isEmpty == false }
    }

    private func save() {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try keychain.save(trimmed)
            token = ""
            hasToken = true
            status = String(localized: "Saved.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try keychain.delete()
            hasToken = false
            status = String(localized: "Removed.")
        } catch {
            status = error.localizedDescription
        }
    }
}
