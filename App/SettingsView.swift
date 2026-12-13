#if !EDITOR_ONLY
import AgentKit
import BuiltinTools
import Providers
import LocalInference
#endif
import CodeEditing
import StudioArt
import SwiftUI

/// Settings, as JetBrains has them: a window to resize, pages in groups down a sidebar with a search over the
/// pages and the settings on them, and where the page is above it. What agents may do without asking is on the
/// Tools page; a project's own settings are in Edit Project.
struct SettingsView: View {
    @AppStorage(SettingsPage.key) private var page = SettingsPage.general
    @State private var search = ""

    private var found: [SettingsPage] { SettingsPage.shown.filter { $0.matches(search) } }

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(SettingsPage.Group.allCases, id: \.self) { group in
                    let pages = found.filter { $0.group == group }
                    if !pages.isEmpty {
                        Section(group.title) {
                            ForEach(pages) { page in
                                Label(page.title, systemImage: page.symbol).tag(page)
                            }
                        }
                    }
                }
            }
            .overlay {
                if found.isEmpty { Text("No settings match").foregroundStyle(.secondary) }
            }
            .searchable(text: $search, placement: .sidebar, prompt: Text("Search"))
            .onChange(of: search) {
                // The first page that has it, unless the one shown does.
                if !page.matches(search), let first = found.first { page = first }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 320)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text(page.group.title).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    Text(page.title).fontWeight(.semibold)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                Divider()
                pageBody
            }
            .navigationTitle("Settings")
        }
        .frame(minWidth: 920, idealWidth: 1180, minHeight: 640, idealHeight: 800)
        #if DEBUG
        // `-StudioSettingsSearch <text>` types it into the search, for screenshots.
        .onAppear { if let text = UserDefaults.standard.string(forKey: "StudioSettingsSearch") { search = text } }
        #endif
    }

    @ViewBuilder private var pageBody: some View {
            Group {
                switch page {
                case .general: GeneralSettings()
                case .editor: EditorSettingsView()
                case .languages: LanguageSettings()
                #if EDITOR_ONLY
                default: EmptyView()
                #else
                case .projects: ProjectsSettings()
                case .sandboxes: SandboxSettings()
                case .docker: DockerSettings()
                case .providers: ModelSettings()
                case .memory: MemorySettings()
                case .skills: SkillsSettings()
                case .messengers: MessengersSettings()
                #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A page of Settings; the one shown last opens next time, and a button that sends the user to one sets it first.
enum SettingsPage: String, CaseIterable, Identifiable {
    case general, projects, sandboxes, docker, providers, memory, skills, editor, languages, messengers

    static let key = "SettingsPage"
    var id: String { rawValue }

    /// The pages this app has: AI Studio Code keeps its appearance, the editor and the languages.
    static var shown: [SettingsPage] {
        #if EDITOR_ONLY
        [.general, .editor, .languages]
        #else
        allCases
        #endif
    }

    enum Group: CaseIterable {
        case app, agents, code, connections

        var title: LocalizedStringKey {
            switch self {
            case .app: "AIStudio"
            case .agents: "Agents"
            case .code: "Code"
            case .connections: "Connections"
            }
        }
    }

    var group: Group {
        switch self {
        case .general, .projects, .sandboxes, .docker: .app
        case .providers, .memory, .skills: .agents
        case .editor, .languages: .code
        case .messengers: .connections
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .projects: "Projects"
        case .sandboxes: "Sandboxes"
        case .docker: "Docker"
        case .providers: "Providers"
        case .memory: "Memory"
        case .skills: "Skills"
        case .editor: "Editor"
        case .languages: "Languages"
        case .messengers: "Messengers"
        }
    }

    /// The title as text, for the search.
    var titleResource: LocalizedStringResource {
        switch self {
        case .general: "General"
        case .projects: "Projects"
        case .sandboxes: "Sandboxes"
        case .docker: "Docker"
        case .providers: "Providers"
        case .memory: "Memory"
        case .skills: "Skills"
        case .editor: "Editor"
        case .languages: "Languages"
        case .messengers: "Messengers"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .projects: "folder"
        case .sandboxes: "checkerboard.shield"
        case .docker: "shippingbox"
        case .providers: "cpu"
        case .memory: "brain"
        case .skills: "book.pages"
        case .editor: "character.cursor.ibeam"
        case .languages: "chevron.left.forwardslash.chevron.right"
        case .messengers: "bubble.left.and.bubble.right"
        }
    }

    /// What is on the page, for the search: in English and Russian, as the user may type either.
    var keywords: [String] {
        switch self {
        case .general: ["appearance", "theme", "dark", "light", "language", "launch", "login", "notifications", "updates", "menu bar", "layout", "dictation", "microphone", "glossary", "speech",
                        "тема", "оформление", "язык", "запуск", "уведомления", "обновления", "раскладка", "диктовка", "микрофон", "глоссарий", "речь"]
        case .projects: ["projects", "folders", "repositories", "layout", "проекты", "папки", "репозитории"]
        case .sandboxes: ["sandbox", "sbx", "cpu", "memory", "network", "hosts", "environment", "container", "apple container",
                          "песочница", "процессоры", "память", "сеть", "хосты", "окружение", "контейнер"]
        case .docker: ["docker", "lima", "engine", "compose", "buildx", "context", "докер", "движок"]
        case .providers: ["provider", "model", "api key", "keys", "effort", "context", "steps", "tokens", "limit", "шаги", "токены", "лимит", "openai", "anthropic", "claude", "deepseek", "gemini",
                          "grok", "openrouter", "ollama", "lm studio", "codex", "chatgpt", "subscription",
                          "local", "mistral.rs", "hugging face", "провайдер", "модель", "ключ", "усилие", "контекст", "подписка", "локальн"]
        case .memory: ["memory", "notes", "remember", "память", "заметки"]
        case .skills: ["skills", "skill.md", "навыки"]
        case .editor: ["editor", "font", "tab", "indent", "format on save", "minimap", "line numbers", "wrap",
                       "редактор", "шрифт", "отступ", "форматирование", "номера строк", "перенос"]
        case .languages: ["languages", "language server", "lsp", "debugger", "go", "dart", "flutter", "swift", "python", "rust", "typescript", "java", "kotlin",
                          "языки", "отладчик", "отладка"]
        case .messengers: ["messengers", "telegram", "discord", "bot", "мессенджеры", "телеграм", "бот"]
        }
    }

    /// Whether the search finds it: by its title, its group's or what is on it.
    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return true }
        let titles = [String(localized: titleResource), rawValue]
        return (titles + keywords).contains { $0.lowercased().contains(query) }
    }

    /// Opens Settings on this page.
    @MainActor func open(with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(rawValue, forKey: Self.key)
        openSettings()
    }
}

#if !EDITOR_ONLY
/// Providers: the default model, which agents without their own use, and each provider's key, saved in its row.
private struct ModelSettings: View {
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @State private var model = ""
    /// The model its agents' subagents read on; empty takes the provider's cheaper one.
    @State private var subagentModel = ""
    /// The provider's models, from its list; nil until loaded or where it has none.
    @State private var models: [ModelChoice]?
    @State private var loadingModels = false
    @State private var modelsProblem: String?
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
                        HStack(spacing: 6) {
                            TextField("Model", text: $model, prompt: Text(verbatim: provider.defaultModel))
                                .labelsHidden()
                                .font(.code())
                                .multilineTextAlignment(.trailing)
                                .onSubmit(saveModel)
                            ModelMenu(models: models, loading: loadingModels, problem: modelsProblem) { model = $0 }
                        }
                    }
                    ModelOptionRows(provider: provider, model: chosenModel)
                    LabeledContent("Subagents") {
                        HStack(spacing: 6) {
                            TextField("Subagents", text: $subagentModel, prompt: Text(verbatim: provider.subagentModel ?? String(localized: "The agent's own model")))
                                .labelsHidden()
                                .font(.code())
                                .multilineTextAlignment(.trailing)
                                .onSubmit(saveSubagentModel)
                            ModelMenu(models: models, loading: loadingModels, problem: nil) { subagentModel = $0 }
                        }
                    }
                    .help("The cheaper model an agent's subagents run reading jobs on — searching, reading, gathering — as Claude Code's Explore runs on Haiku — and that sums a long conversation up. Writing jobs run on the agent's own model; the agent may choose otherwise for a job.")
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
            Section {
                AgentLimitRows()
            } header: {
                Text("Every agent")
            } footer: {
                Text("A run pauses after this many steps and goes on when asked; an answer is at most this many tokens long. An agent can have its own on the Agents page.")
            }
            Section {
                LabeledContent("Local Models") {
                    Button("Open Local Models…") {
                        NotificationCenter.default.post(name: SidebarItem.openNotification, object: SidebarItem.models.rawValue)
                        // The window clicked in is Settings; it steps aside for the main window's section.
                        NSApp.keyWindow?.performClose(nil)
                    }
                }
            } footer: {
                Text("Open models run privately on this Mac's GPU: find one on Hugging Face, download it, and use it here or for one agent.")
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
        .onChange(of: subagentModel) { saveSubagentModel() }
        .task(id: "\(providerID) \(keysVersion)") { await loadModels() }
    }

    /// The provider's own description of the model in use, when its list has it.
    private var chosenModel: ModelChoice? {
        let id = model.isEmpty ? provider.defaultModel : model
        return models?.first { $0.id == id }
    }

    private func loadModels() async {
        models = nil
        modelsProblem = nil
        guard Self.isReady(provider) else { return }
        loadingModels = true
        defer { loadingModels = false }
        let kind = provider
        do {
            let key = kind.needsKey ? try? kind.keychain.read() : nil
            let list = try await kind.models(apiKey: key ?? nil)
            if let list {
                ProviderSettings.remember(list, of: kind)
                #if !EDITOR_ONLY
                ProviderModels.shared.keep(list, of: kind)
                #endif
            }
            guard kind == provider else { return }
            models = list
        } catch {
            guard kind == provider else { return }
            modelsProblem = error.localizedDescription
        }
    }

    /// Has a key, or needs none.
    static func isReady(_ kind: ProviderKind) -> Bool { kind.isReady }

    private func load() {
        model = UserDefaults.standard.string(forKey: ProviderSettings.modelKey(for: provider)) ?? ""
        subagentModel = UserDefaults.standard.string(forKey: ProviderSettings.subagentModelKey(for: provider)) ?? ""
    }

    private func saveSubagentModel() {
        UserDefaults.standard.set(subagentModel.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.subagentModelKey(for: provider))
    }

    private func saveModel() {
        UserDefaults.standard.set(model.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.modelKey(for: provider))
    }
}

/// One provider: whether it has a key, and saving or removing it in place.
/// The provider's models to pick from, beside the field where any model can be typed.
private struct ModelMenu: View {
    let models: [ModelChoice]?
    let loading: Bool
    let problem: String?
    let pick: (String) -> Void

    var body: some View {
        if loading {
            ProgressView().controlSize(.small)
        } else if let models, !models.isEmpty {
            Menu {
                ForEach(models) { model in
                    Button {
                        pick(model.id)
                    } label: {
                        Text(verbatim: model.name.map { "\($0) · \(model.id)" } ?? model.id)
                        if let context = model.context { Text("Context \(ModelOptionRows.tokens(context))") }
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("The provider’s models; any other it has can be typed")
            .accessibilityLabel("Models")
        } else if let problem {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(StudioColor.waiting)
                .help(Text(verbatim: problem))
                .accessibilityLabel("The models couldn’t be listed")
        }
    }
}

/// How hard the model thinks and how much of the conversation it gets, kept per provider.
struct ModelOptionRows: View {
    let provider: ProviderKind
    let model: ModelChoice?
    @State private var effort = ""
    @State private var context = 0

    /// The model's own levels when its provider lists them, else the provider's.
    private var efforts: [String] { model?.efforts ?? provider.efforts }

    var body: some View {
        Group {
            if !efforts.isEmpty {
                Picker("Effort", selection: $effort) {
                    Text(model?.defaultEffort.map { String(localized: "Model’s default (\($0))") } ?? String(localized: "Model’s default")).tag("")
                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag($0) }
                    if !effort.isEmpty, !efforts.contains(effort) { Text(verbatim: effort).tag(effort) }
                }
            }
            if provider.offersContext {
                Picker("Context", selection: $context) {
                    Text(model?.context.map { String(localized: "Model’s window (\(Self.tokens($0)))") } ?? String(localized: "Model’s window")).tag(0)
                    ForEach(provider.contexts(for: model), id: \.self) { Text(verbatim: Self.tokens($0)).tag($0) }
                    if context > 0, !provider.contexts(for: model).contains(context) { Text(verbatim: Self.tokens(context)).tag(context) }
                }
                .help(provider.subscription == nil
                      ? "Older turns are left out when the conversation grows past it, which keeps long chats within the model and their cost down"
                      : "The window the program asks its model for; older turns are left out past it")
            }
        }
        .onAppear(perform: load)
        .onChange(of: provider) { load() }
        .onChange(of: effort) { UserDefaults.standard.set(effort, forKey: ProviderSettings.effortKey(for: provider)) }
        .onChange(of: context) { UserDefaults.standard.set(context, forKey: ProviderSettings.contextKey(for: provider)) }
    }

    private func load() {
        effort = UserDefaults.standard.string(forKey: ProviderSettings.effortKey(for: provider)) ?? ""
        context = UserDefaults.standard.integer(forKey: ProviderSettings.contextKey(for: provider))
    }

    /// 200K, 1M.
    static func tokens(_ count: Int) -> String {
        count >= 1_000_000 && count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : "\(count / 1_000)K"
    }
}

private struct ProviderKeyRow: View {
    let kind: ProviderKind
    let changed: () -> Void
    @State private var key = ""
    @State private var editing = false
    @State private var status: String?

    private var hasKey: Bool { kind.keychain.isSavedForView == true }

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
                } else if let program = kind.subscription {
                    Text("Signed in through \(program.name)").font(.caption).foregroundStyle(.secondary)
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
            if let program = kind.subscription {
                Text("Your subscription, through \(program.name) on this Mac as you signed it in; AI Studio never sees the login. It talks but doesn’t use tools: to work on a project with it, choose \(program.name) as an agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
#endif

/// AI Studio itself: how it looks, whether it has a Dock icon, and its updates.
private struct GeneralSettings: View {
    @AppStorage(DockPresence.defaultsKey) private var hidesFromDock = false
    @AppStorage(SoftwareUpdate.automaticKey) private var checksForUpdates = true
    @AppStorage(AppTheme.defaultsKey) private var theme = AppTheme.system.rawValue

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
                Text("Appearance")
            } footer: {
                Text("The editor’s colours follow: JetBrains Light or Dark.")
            }
            #if !EDITOR_ONLY
            DictationSettings()
            Section {
                Toggle("Hide from the Dock", isOn: $hidesFromDock)
                    .onChange(of: hidesFromDock) { DockPresence.apply() }
            } footer: {
                Text("AI Studio stays in the menu bar; open its window from there.")
            }
            #endif
            Section {
                UpdateRow(update: .shared)
                Toggle("Check for updates automatically", isOn: $checksForUpdates)
            } header: {
                Text("Updates")
            } footer: {
                Text("Once a day, from the releases on GitHub. Nothing is installed until you say so, and only a release signed like this copy.")
            }
        }
        .formStyle(.grouped)
    }
}

#if !EDITOR_ONLY
/// Dictation into chats and tasks: its language and the glossary of words speech recognition doesn't know.
private struct DictationSettings: View {
    @AppStorage(Dictation.languageKey) private var language = Dictation.locale.identifier
    @AppStorage(Dictation.glossaryKey) private var glossary = ""

    var body: some View {
        Section {
            Picker("Language", selection: $language) {
                ForEach(languages, id: \.self) { code in
                    Text(verbatim: Locale.current.localizedString(forIdentifier: code) ?? code).tag(code)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Glossary")
                TextEditor(text: $glossary)
                    .font(.code())
                    .frame(minHeight: 90)
                    .scrollContentBackground(.hidden)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioColor.hairline))
            }
        } header: {
            Text("Dictation")
        } footer: {
            Text("Transcribed on this Mac. The glossary: names, products and words speech recognition doesn’t know, one a line; after a colon, how one comes out wrong, separated by commas — e.g. “Kubernetes: кубер нетис”. Lines starting with # are notes.")
        }
    }

    /// The offered languages, with the chosen one even if it isn't among them.
    private var languages: [String] {
        Dictation.languages.contains(language) ? Dictation.languages : [language] + Dictation.languages
    }
}
#endif

/// How projects' pages are laid out. Their sandboxes' template is on the Sandboxes page; a project's own
/// settings — repositories, environment, team, task sources, hooks — are in its Edit Project.
private struct ProjectsSettings: View {
    @AppStorage(ProjectLayout.key) private var projectLayout = ProjectLayout.unified

    var body: some View {
        Form {
            Section {
                Picker("Layout", selection: Binding(get: { projectLayout.shown }, set: { projectLayout = $0 })) {
                    ForEach(ProjectLayout.offered) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Project page")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(projectLayout.shown.detail)
                    Text("Also in the View menu and on the project’s bar.")
                }
            }
            Section {
                Text("A project’s repositories, environment, agents, task sources and hooks are set in the project itself: Edit Project on its page.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// This copy's version, what GitHub has, and the button that looks or installs.
private struct UpdateRow: View {
    let update: SoftwareUpdate

    var body: some View {
        LabeledContent {
            switch update.state {
            case .checking, .installing:
                ProgressView().controlSize(.small)
            case .available(let release):
                Button("Install \(release.version.description) and Reopen") { Task { await update.install(release) } }
                    .buttonStyle(.borderedProminent)
            default:
                Button("Check Now") { Task { await update.check() } }
            }
        } label: {
            Text(verbatim: "\(SoftwareUpdate.appName) \(SoftwareUpdate.current?.description ?? "—")")
            switch update.state {
            case .upToDate: Text("Up to date")
            case .available(let release): Text("\(release.version.description) is out")
            case .failed(let message): Text(verbatim: message).foregroundStyle(StudioColor.failure)
            default: EmptyView()
            }
        }
    }
}

/// Whether AI Studio has a Dock icon. Without one it lives in the menu bar, as an accessory app.
enum DockPresence {
    static let defaultsKey = "HidesFromDock"

    @MainActor static func apply() {
        let hides = UserDefaults.standard.bool(forKey: defaultsKey)
        NSApp.setActivationPolicy(hides ? .accessory : .regular)
        // An accessory app's windows would otherwise slip behind the app before it.
        if hides { NSApp.activate() }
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

/// The code editor: its font and spacing, indentation, line wrapping and what shows beside the text.
private struct EditorSettingsView: View {
    @AppStorage(EditorSettings.Key.fontName) private var fontName = ""
    @AppStorage(EditorSettings.Key.fontSize) private var fontSize = EditorSettings.Defaults.fontSize
    @AppStorage(EditorSettings.Key.lineHeight) private var lineHeight = EditorSettings.Defaults.lineHeight
    @AppStorage(EditorSettings.Key.letterSpacing) private var letterSpacing = EditorSettings.Defaults.letterSpacing
    @AppStorage(EditorSettings.Key.tabWidth) private var tabWidth = EditorSettings.Defaults.tabWidth
    @AppStorage(EditorSettings.Key.indentWithTabs) private var indentWithTabs = false
    @AppStorage(EditorSettings.Key.wrapLines) private var wrapLines = false
    @AppStorage(EditorSettings.Key.showMinimap) private var showMinimap = EditorSettings.Defaults.showMinimap
    @AppStorage(EditorSettings.Key.showFolding) private var showFolding = EditorSettings.Defaults.showFolding
    @AppStorage(EditorSettings.Key.showInvisibles) private var showInvisibles = false
    @AppStorage(EditorSettings.Key.columnGuide) private var columnGuide = EditorSettings.Defaults.columnGuide
    @AppStorage(EditorSettings.Key.bracketEmphasis) private var bracketEmphasis = EditorSettings.Defaults.bracketEmphasis
    @AppStorage(ExternalEditor.key) private var externalEditor = ""
    @AppStorage(EditorSettings.Key.filesOnRight) private var filesOnRight = true
    @State private var families: [String] = []
    @State private var editors: [ExternalEditor.App] = []

    var body: some View {
        Form {
            Section("Font") {
                Picker("Font", selection: $fontName) {
                    Text("SF Mono (system)").tag("")
                    Divider()
                    ForEach(families, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                LabeledContent("Size") {
                    HStack {
                        Slider(value: $fontSize, in: 9...24, step: 0.5)
                        Text(verbatim: fontSize.formatted(.number.precision(.fractionLength(0...1))) + " pt")
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                LabeledContent("Line height") {
                    HStack {
                        Slider(value: $lineHeight, in: 1.0...2.0, step: 0.05)
                        Text(verbatim: lineHeight.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                LabeledContent("Letter spacing") {
                    HStack {
                        Slider(value: $letterSpacing, in: 0.9...1.3, step: 0.01)
                        Text(verbatim: letterSpacing.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                Text(verbatim: "func main() {\n\tfmt.Println(\"0O 1lI {}[]()\")\n}")
                    .font(Font(EditorSettings.font(family: fontName, size: fontSize)))
                    .lineSpacing(CGFloat(fontSize * (lineHeight - 1)))
                    .tracking(CGFloat((letterSpacing - 1) * fontSize))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            Section("Indentation") {
                Picker("Indent with", selection: $indentWithTabs) {
                    Text("Spaces").tag(false)
                    Text("Tabs").tag(true)
                }
                .pickerStyle(.segmented)
                Picker("Tab width", selection: $tabWidth) {
                    ForEach([2, 3, 4, 8], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section("Text") {
                Toggle("Wrap long lines", isOn: $wrapLines)
                Toggle("Show spaces and tabs", isOn: $showInvisibles)
                Picker("Matching bracket", selection: $bracketEmphasis) {
                    Text("Flash").tag(EditorSettings.BracketStyle.flash.rawValue)
                    Text("Box").tag(EditorSettings.BracketStyle.bordered.rawValue)
                    Text("Underline").tag(EditorSettings.BracketStyle.underline.rawValue)
                    Text("None").tag(EditorSettings.BracketStyle.none.rawValue)
                }
                Picker("Column guide", selection: $columnGuide) {
                    Text("None").tag(0)
                    ForEach([80, 100, 120], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
            }
            Section("Layout") {
                Picker("Code", selection: $filesOnRight) {
                    Text("Left, files on the right").tag(true)
                    Text("Right, files on the left").tag(false)
                }
                .pickerStyle(.radioGroup)
            }
            Section("Beside the text") {
                Toggle("Minimap", isOn: $showMinimap)
                Toggle("Code folding", isOn: $showFolding)
            }
            Section {
                Picker("Open files in", selection: $externalEditor) {
                    Text("Only AI Studio").tag("")
                    if !editors.isEmpty { Divider() }
                    ForEach(editors) { app in
                        Label {
                            Text(verbatim: app.name)
                        } icon: {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path(percentEncoded: false)))
                        }
                        .tag(app.id)
                    }
                }
                .task { editors = ExternalEditor.installed }
            } header: {
                Text("Another editor")
            } footer: {
                Text("A button over each file and diff opens it there; editors with links open it at the line. Only the editors installed on this Mac are listed.")
            }
            Section {
                Button("Restore Defaults") {
                    for key in [EditorSettings.Key.fontName, EditorSettings.Key.fontSize, EditorSettings.Key.lineHeight, EditorSettings.Key.letterSpacing,
                                EditorSettings.Key.tabWidth, EditorSettings.Key.indentWithTabs, EditorSettings.Key.wrapLines, EditorSettings.Key.showMinimap,
                                EditorSettings.Key.showFolding, EditorSettings.Key.showInvisibles, EditorSettings.Key.columnGuide, EditorSettings.Key.bracketEmphasis] {
                        UserDefaults.standard.removeObject(forKey: key)
                    }
                }
            } footer: {
                Text("Open files change at once.")
            }
        }
        .formStyle(.grouped)
        .task { families = EditorSettings.monospacedFamilies }
    }
}

/// What comes from each language's tools: formatting through its server, Flutter's hot reload, diagrams.
private struct LanguageSettings: View {
    @AppStorage(ProjectDebugger.hotReloadOnSaveKey) private var hotReloadOnSave = true
    @AppStorage(EditorSettings.Key.formatOnSave) private var formatOnSave = false

    var body: some View {
        Form {
            Section {
                Toggle("Format on save", isOn: $formatOnSave)
            } header: {
                Text("Language servers")
            } footer: {
                Text("Completions, definitions and problems come from each language's server on the project's host. Saving formats the file with its server's formatter (gofmt, rustfmt, clang-format…) when this is on.")
            }
            Section {
                ReleaseToolRow(label: "PlantUML", updates: ToolUpdates.plantUML, removeTitle: "Remove PlantUML")
            } header: {
                Text("Diagrams")
            } footer: {
                Text("PlantUML files and ```plantuml blocks in Markdown show as diagrams, drawn by PlantUML’s native build for Apple silicon — no Java or Graphviz.")
            }
            Section {
                Toggle("Hot reload a Flutter app on saving", isOn: $hotReloadOnSave)
            } header: {
                Text("Flutter")
            } footer: {
                Text("While a Flutter app is being debugged, saving a Dart file reloads it in the running app.")
            }
        }
        .formStyle(.grouped)
    }
}
