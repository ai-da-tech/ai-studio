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
            Tab("Providers", systemImage: "cpu") { ModelSettings() }
            Tab("Permissions", systemImage: "hand.raised") { PermissionSettings() }
            Tab("Task Sources", systemImage: "tray.and.arrow.down") { TaskSourceSettings() }
            Tab("Appearance", systemImage: "paintpalette") { AppearanceSettings() }
        }
        .frame(width: 600, height: 560)
    }
}

/// Providers: the default model, which agents without their own use, and each provider's key, saved in its row.
private struct ModelSettings: View {
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @State private var model = ""
    /// Bumped when a key is saved or removed, so the rows and the picker show it.
    @State private var keysVersion = 0

    private var provider: ProviderKind { ProviderKind(rawValue: providerID) ?? .openAI }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $providerID) {
                    ForEach(ProviderKind.allCases) { kind in
                        Text(verbatim: kind.title + (Self.isReady(kind) ? "" : " — " + String(localized: "no key"))).tag(kind.rawValue)
                    }
                }
                if provider != .onDevice {
                    LabeledContent("Model") {
                        TextField("Model", text: $model, prompt: Text(verbatim: provider.defaultModel))
                            .labelsHidden()
                            .font(.body.monospaced())
                            .multilineTextAlignment(.trailing)
                            .onSubmit(saveModel)
                    }
                }
                if !Self.isReady(provider) {
                    Text("\(provider.title) has no key yet: add it below, or pick another provider.")
                        .font(.callout)
                        .foregroundStyle(StudioColor.waiting)
                }
            } header: {
                Text("Default model")
            } footer: {
                Text("Chats, automations and agents set to “As in Settings” use it; an agent can have its own on the Agents page or in a project’s team.")
            }
            Section("Keys") {
                ForEach(ProviderKind.allCases) { kind in
                    ProviderKeyRow(kind: kind) { keysVersion += 1 }
                }
            }
            .id(keysVersion)
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: providerID) { load() }
        .onChange(of: model) { saveModel() }
    }

    /// Has a key, or needs none.
    static func isReady(_ kind: ProviderKind) -> Bool {
        !kind.needsKey || ((try? kind.keychain.read()) ?? nil)?.isEmpty == false
    }

    private func load() {
        model = UserDefaults.standard.string(forKey: ProviderSettings.modelKey(for: provider)) ?? ""
    }

    private func saveModel() {
        UserDefaults.standard.set(model.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.modelKey(for: provider))
    }
}

/// One provider: whether it has a key, and saving or removing it in place.
private struct ProviderKeyRow: View {
    let kind: ProviderKind
    let changed: () -> Void
    @State private var key = ""
    @State private var editing = false
    @State private var status: String?

    private var hasKey: Bool { ((try? kind.keychain.read()) ?? nil)?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: kind.title)
                Spacer()
                if kind == .onDevice {
                    if let reason = FoundationModelsBackend.unavailableReason {
                        Text(verbatim: reason).font(.caption).foregroundStyle(StudioColor.waiting).lineLimit(2)
                    } else {
                        Label("On this Mac, no key", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                } else if !kind.needsKey {
                    Text("Local server, no key").font(.caption).foregroundStyle(.secondary)
                } else if hasKey && !editing {
                    Label("Key saved", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(StudioColor.success)
                    Menu {
                        Button("Replace Key…") { editing = true }
                        Button("Remove Key", role: .destructive, action: remove)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Key options")
                } else if !editing {
                    Button("Add Key…") { editing = true }
                        .controlSize(.small)
                }
            }
            if editing {
                HStack {
                    SecureField("API key", text: $key, prompt: Text("Paste the key"))
                        .labelsHidden()
                        .onSubmit(save)
                    Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") {
                        editing = false
                        key = ""
                    }
                }
            }
            if let status {
                Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
            }
            if kind == .onDevice {
                Text("Free, private and offline. It talks but doesn’t use tools, so agents on it can’t act.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func save() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try kind.keychain.save(trimmed)
            key = ""
            editing = false
            status = nil
            changed()
        } catch {
            status = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try kind.keychain.delete()
            changed()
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
