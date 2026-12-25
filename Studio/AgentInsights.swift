import AgentClients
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
                ForEach(ProviderKind.models.filter { $0 != .claudeSubscription && $0 != .chatGPTSubscription }) {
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
