import AgentKit
import BuiltinTools
import SwiftUI

/// Settings: which model the default agent talks to, its key, and the tools it may use without asking.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Model", systemImage: "cpu") { ModelSettings() }
            Tab("Permissions", systemImage: "hand.raised") { PermissionSettings() }
        }
        .frame(width: 520, height: 340)
    }
}

private struct ModelSettings: View {
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @State private var model = ""
    @State private var key = ""
    @State private var hasKey = false
    @State private var status: String?

    private var provider: ProviderKind { ProviderKind(rawValue: providerID) ?? .openAI }

    var body: some View {
        Form {
            Picker("Provider", selection: $providerID) {
                ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            }
            TextField("Model", text: $model, prompt: Text(verbatim: provider.defaultModel))
                .font(.body.monospaced())
                .onSubmit(saveModel)
            if provider.needsKey {
                SecureField("API key", text: $key, prompt: Text(hasKey ? "Saved in the keychain" : "Paste the key"))
                    .onSubmit(saveKey)
                HStack {
                    Button("Save Key", action: saveKey)
                        .disabled(key.isEmpty)
                    if hasKey {
                        Button("Remove Key", role: .destructive, action: removeKey)
                    }
                    Spacer()
                    if let status {
                        Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Runs on this Mac; no key needed. Start the server first.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: providerID) { load() }
        .onChange(of: model) { saveModel() }
    }

    private func load() {
        let stored = UserDefaults.standard.string(forKey: ProviderSettings.modelKey(for: provider)) ?? ""
        model = stored
        key = ""
        status = nil
        hasKey = ((try? provider.keychain.read()) ?? nil)?.isEmpty == false
    }

    private func saveModel() {
        UserDefaults.standard.set(model.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.modelKey(for: provider))
    }

    private func saveKey() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try provider.keychain.save(trimmed)
            key = ""
            hasKey = true
            status = String(localized: "Saved.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func removeKey() {
        do {
            try provider.keychain.delete()
            hasKey = false
            status = String(localized: "Removed.")
        } catch {
            status = error.localizedDescription
        }
    }
}

/// Tools allowed for the whole agent, each with a way to take the permission back.
private struct PermissionSettings: View {
    private let agent = AgentProfile.general
    @State private var granted: [String] = []

    var body: some View {
        Form {
            Section {
                if granted.isEmpty {
                    Text("Nothing yet. When AI Studio asks before running a tool, “Allow for @\(agent.id)” adds it here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(granted, id: \.self) { tool in
                    HStack {
                        Text(verbatim: tool).font(.body.monospaced())
                        Spacer()
                        Button("Revoke") {
                            AgentGrants.revoke(tool, for: agent.id)
                            load()
                        }
                    }
                }
            } header: {
                Text("Allowed for @\(agent.id) without asking")
            } footer: {
                Text("Reading files, Spotlight and the clipboard never ask. The shell and screenshots ask every time.")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
    }

    private func load() {
        granted = AgentGrants.tools(for: agent.id).sorted()
    }
}
