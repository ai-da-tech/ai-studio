import Store
import SwiftUI

enum ModelBackup {
    static func key(_ handle: String, _ provider: ProviderKind, _ project: UUID?) -> String {
        "BackupModel.\(project?.uuidString ?? "shared").\(handle).\(provider.rawValue)"
    }

    static func choice(handle: String, provider: ProviderKind, project: UUID?) -> String? {
        let defaults = UserDefaults.standard
        for scope in [project, nil] {
            if let value = defaults.string(forKey: key(handle, provider, scope)),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return nil
    }
}

struct AgentBackupSection: View {
    let handle: String
    var project: UUID?
    @State private var provider = ProviderKind.openAI

    var body: some View {
        Section {
            Picker("Provider", selection: $provider) {
                ForEach(ProviderKind.allCases.filter { $0 != .claudeSubscription && $0 != .chatGPTSubscription }) {
                    Text(verbatim: $0.title).tag($0)
                }
            }
            let key = ModelBackup.key(handle, provider, project)
            BackupName(key: key).id(key)
        } header: {
            Text("Backup model")
        } footer: {
            Text("After temporary provider errors exhaust retries, use this model on the same provider for the rest of the run. Leave empty to inherit. Applies to built-in API runs only.")
        }
    }

    private struct BackupName: View {
        @AppStorage var model: String
        init(key: String) { _model = AppStorage(wrappedValue: "", key) }
        var body: some View { TextField("Backup model ID", text: $model) }
    }
}

struct AgentActivitySection: View {
    let handle: String
    let store: TaskStore?
    let projects: [Project]
    @State private var selected: UUID?
    @State private var days = 30
    @State private var report: Store.AgentActivity?
    @State private var failure: String?
    @State private var refresh = 0

    private var project: UUID? {
        selected.flatMap { id in projects.contains { $0.id == id } ? id : nil } ?? projects.first?.id
    }

    var body: some View {
        if let store, let project {
            Section {
                if projects.count > 1 {
                    Picker("Project", selection: Binding(get: { project }, set: { selected = $0 })) {
                        ForEach(projects) { Text(verbatim: $0.name).tag($0.id) }
                    }
                }
                Picker("Days", selection: $days) {
                    ForEach([7, 30, 90], id: \.self) { Text(verbatim: String($0)).tag($0) }
                }.pickerStyle(.segmented)
                if let report {
                    LabeledContent("Tasks", value: report.tasks.formatted())
                    LabeledContent("Recorded turns", value: report.turns.formatted())
                    LabeledContent("Turns with errors", value: report.errors.formatted())
                    LabeledContent("Accepted answers", value: report.accepted.formatted())
                    LabeledContent("Needs rework", value: report.rework.formatted())
                    let rated = report.accepted + report.rework
                    if rated > 0 {
                        LabeledContent("Accepted among rated", value: (Double(report.accepted) / Double(rated)).formatted(.percent.precision(.fractionLength(0))))
                    }
                    LabeledContent("Turns with token data", value: "\(report.measured) / \(report.turns)")
                    LabeledContent("Recorded tokens", value: report.measured == 0 ? "—" : report.tokens.formatted())
                } else if let failure {
                    Text(verbatim: failure).foregroundStyle(.secondary)
                } else { ProgressView().controlSize(.small) }
                Button("Refresh") { refresh += 1 }
            } header: {
                Text("Agent activity")
            } footer: {
                Text("Counts saved task turns, including subtasks. A turn without an error does not imply the task was accepted.")
            }
            .task(id: "\(handle).\(project).\(days).\(refresh)") {
                report = nil
                failure = nil
                let since = Date.now.addingTimeInterval(-Double(days) * 86400)
                do {
                    let result = try await Task.detached(priority: .utility) { [handle] in
                        try store.activity(handle: handle, project: project, since: since)
                    }.value
                    if !Task.isCancelled { report = result }
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
        }
    }
}
