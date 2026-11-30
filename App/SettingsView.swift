import AgentKit
import BuiltinTools
import Providers
import StudioArt
import SwiftUI

/// Settings: which model the default agent talks to, its key, the tools it may use without asking,
/// and the app icon.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Model", systemImage: "cpu") { ModelSettings() }
            Tab("Agents", systemImage: "person.2") { AgentModelSettings() }
            Tab("Permissions", systemImage: "hand.raised") { PermissionSettings() }
            Tab("Task Sources", systemImage: "tray.and.arrow.down") { TaskSourceSettings() }
            Tab("Appearance", systemImage: "paintpalette") { AppearanceSettings() }
        }
        .frame(width: 540, height: 420)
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
            if provider != .onDevice {
                TextField("Model", text: $model, prompt: Text(verbatim: provider.defaultModel))
                    .font(.body.monospaced())
                    .onSubmit(saveModel)
            }
            if provider == .onDevice {
                Text("Apple’s on-device model: free, private and offline. It talks but doesn’t use tools, so agents on it can’t act.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let reason = FoundationModelsBackend.unavailableReason {
                    Text(verbatim: reason)
                        .font(.callout)
                        .foregroundStyle(StudioColor.waiting)
                }
            } else if provider.needsKey {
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

/// A provider and model per built-in agent, or the ones from the Model tab.
private struct AgentModelSettings: View {
    var body: some View {
        Form {
            Section {
                ForEach(AgentProfile.builtIn) { agent in
                    AgentModelRow(agentID: agent.id)
                }
            } footer: {
                Text("An agent without its own model uses the one from the Model tab. A cheap model is enough for @review.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AgentModelRow: View {
    let agentID: String
    @State private var providerID = ""
    @State private var model = ""

    private var provider: ProviderKind? { ProviderKind(rawValue: providerID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(selection: $providerID) {
                Text("Same as for all").tag("")
                ForEach(ProviderKind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
            } label: {
                Text(verbatim: "@\(agentID)").font(.body.monospaced())
            }
            if let provider {
                TextField("Model", text: $model, prompt: Text(verbatim: ProviderSettings.model(for: provider)))
                    .font(.body.monospaced())
                if provider.needsKey, ((try? provider.keychain.read()) ?? nil)?.isEmpty != false {
                    Text("Add an API key for \(provider.title) in the Model tab.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
        }
        .onAppear {
            providerID = ProviderSettings.ownProvider(for: agentID)?.rawValue ?? ""
            model = UserDefaults.standard.string(forKey: ProviderSettings.agentModelKey(agentID)) ?? ""
        }
        .onChange(of: providerID) {
            UserDefaults.standard.set(providerID.isEmpty ? nil : providerID, forKey: ProviderSettings.agentProviderKey(agentID))
        }
        .onChange(of: model) {
            UserDefaults.standard.set(model.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.agentModelKey(agentID))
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

/// The app icon picker: the chosen icon shows in the Dock while AI Studio runs; or no Dock icon at all.
private struct AppearanceSettings: View {
    @AppStorage(AppIconChoice.defaultsKey) private var iconID = HaloIcon.standard.rawValue
    @AppStorage(DockPresence.defaultsKey) private var hidesFromDock = false
    @AppStorage(AppTheme.defaultsKey) private var theme = AppTheme.system.rawValue

    private var selected: HaloIcon { AppIconChoice.resolve(iconID) }

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: $theme) {
                    ForEach(AppTheme.allCases) { choice in
                        Label(choice.title, systemImage: choice.symbol).tag(choice.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: theme) { AppTheme.apply() }
            } header: {
                Text("Theme")
            } footer: {
                Text("The editor’s colours follow: JetBrains Light or Dark.")
            }
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 12) {
                    ForEach(AppIconChoice.options) { icon in
                        Button {
                            iconID = icon.rawValue
                            AppIconChoice.apply(icon)
                        } label: {
                            VStack(spacing: 6) {
                                HaloIconView(icon)
                                    .frame(width: 56, height: 56)
                                    .padding(4)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                                            .strokeBorder(Color.accentColor, lineWidth: 2.5)
                                            .opacity(icon == selected ? 1 : 0)
                                    }
                                Text(icon.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(icon == selected ? .primary : .secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(icon.title))
                        .accessibilityAddTraits(icon == selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("App Icon")
            } footer: {
                Text("The Dock shows the chosen icon while AI Studio is running.")
            }
            Section {
                Toggle("Hide from the Dock", isOn: $hidesFromDock)
                    .onChange(of: hidesFromDock) { DockPresence.apply() }
            } footer: {
                Text("AI Studio stays in the menu bar; open its window from there.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Whether AI Studio has a Dock icon. Without one it lives in the menu bar, as an accessory app.
enum DockPresence {
    static let defaultsKey = "HidesFromDock"

    @MainActor static func apply() {
        let hides = UserDefaults.standard.bool(forKey: defaultsKey)
        NSApp.setActivationPolicy(hides ? .accessory : .regular)
        // An accessory app's windows would otherwise slip behind the app before it.
        if hides { NSApp.activate() } else if AppIconChoice.current() != .standard { AppIconChoice.apply(AppIconChoice.current()) }
    }
}

/// Light, dark, or as the system is; the editor's JetBrains colours follow.
enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark

    static let defaultsKey = "Theme"
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    static var current: AppTheme {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(AppTheme.init(rawValue:)) ?? .system
    }

    @MainActor static func apply() {
        NSApp.appearance = switch current {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}
