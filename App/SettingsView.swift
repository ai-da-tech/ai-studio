#if !EDITOR_ONLY
import AgentKit
import BuiltinTools
import Providers
import LocalInference
import Store
#endif
import CodeEditing
import Environments
import ServiceManagement
import Terminals
import StudioArt
import SwiftUI
import SourceControl

/// Settings, as JetBrains has them: a window to resize, pages in groups down a sidebar with a search over the
/// pages and the settings on them, and where the page is above it. Agents' providers, rules, skills and tools are
/// on the Agents row's tabs in the main window; a project's own settings are in Edit Project.
struct SettingsView: View {
    @AppStorage(SettingsPage.key) private var page = SettingsPage.general

    var body: some View {
        // A column of its own rather than a split view's sidebar: in the Settings window SwiftUI kept the sidebar at
        // 144 points whatever width it was given, and "Messengers" was cut off (2026-12-13).
        HStack(spacing: 0) {
            SettingsSidebar(page: $page)
                .frame(width: 230)
                .background(.background.secondary)
            Divider()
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
                .studioGlassBar()
                Divider()
                pageBody
            }
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Settings")
        .frame(minWidth: 920, idealWidth: 1180, minHeight: 640, idealHeight: 800)
    }

    @ViewBuilder private var pageBody: some View {
        Group {
            switch page {
            case .general: GeneralSettings()
            case .editor: EditorSettingsView()
            case .completion:
                Form {
                    EditorCompletionSettings()
                    #if !EDITOR_ONLY
                    InlineSuggestionSettings()
                    #endif
                }.formStyle(.grouped)
            case .snippets: Form { EditorSnippetsSection() }.formStyle(.grouped)
            case .terminal: TerminalPreferences()
            case .git: GitPreferences()
            case .languages: LanguageSettings()
            #if EDITOR_ONLY
            case .projects, .dictation, .agentWork: GeneralSettings()
            #else
            case .projects: ProjectsSettings()
            case .dictation: Form { DictationSettings() }.formStyle(.grouped)
            case .agentWork:
                Form {
                    AgentWorkSettings()
                    NotificationSettings()
                }.formStyle(.grouped)
            #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SettingsSidebar: View {
    @Binding var page: SettingsPage
    @State private var search = ""
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let found = SettingsPage.shown.filter { $0.matches(query) }
        #if !EDITOR_ONLY
        let links = MovedSetting.allCases.filter { $0.matches(query) }
        #endif
        VStack(spacing: 0) {
            TextField("Search", text: $search, prompt: Text("Search"))
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 4)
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
                #if !EDITOR_ONLY
                if !links.isEmpty {
                    Section {
                        ForEach(links, id: \.self) { moved in
                            Button(moved.title) { moved.open(with: openWindow) }
                                .buttonStyle(.link)
                        }
                    }
                }
                #endif
            }
            .overlay {
                #if EDITOR_ONLY
                if found.isEmpty { Text("No settings match").foregroundStyle(.secondary) }
                #else
                if found.isEmpty && links.isEmpty { Text("No settings match").foregroundStyle(.secondary) }
                #endif
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        // Filter immediately, but avoid constructing a succession of forms mid-word.
        .task(id: query) {
            guard !query.isEmpty, let first = found.first, !found.contains(page) else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            if !found.contains(page) { page = first }
        }
        #if DEBUG
        // `-StudioSettingsSearch <text>` types it into the search, for screenshots.
        .onAppear { if let text = UserDefaults.standard.string(forKey: "StudioSettingsSearch") { search = text } }
        #endif
    }
}

/// A page of Settings; the one shown last opens next time, and a button that sends the user to one sets it first.
enum SettingsPage: String, CaseIterable, Identifiable {
    // Messengers went to Agents → Messengers: Settings keeps only the app's own preferences (the check of 2026-12-14).
    case general, projects, agentWork, dictation, editor, completion, snippets, terminal, git, languages

    static let key = "SettingsPage"
    var id: String { rawValue }

    /// Only show pages available in this app.
    static var shown: [SettingsPage] {
        #if EDITOR_ONLY
        [.general, .editor, .completion, .snippets, .terminal, .git, .languages]
        #else
        allCases
        #endif
    }

    enum Group: CaseIterable {
        case app, code

        var title: LocalizedStringKey {
            switch self {
            // The product's name as every text writes it, not the bundle's (the check of 2026-12-14).
            #if EDITOR_ONLY
            case .app: "AI Studio Code"
            #else
            case .app: "AI Studio"
            #endif
            case .code: "Code"
            }
        }
    }

    var group: Group {
        switch self {
        case .general, .projects, .agentWork, .dictation: .app
        case .editor, .completion, .snippets, .terminal, .git, .languages: .code
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .projects: "Projects"
        case .editor: "Editor"
        case .git: "Git"
        case .terminal: "Terminal"
        case .snippets: "Code Snippets"
        case .completion: "Code Completion"
        case .dictation: "Dictation"
        case .agentWork: "Agents at Work"
        case .languages: "Languages"
        }
    }

    /// The title as text, for the search.
    var titleResource: LocalizedStringResource {
        switch self {
        case .general: "General"
        case .projects: "Projects"
        case .editor: "Editor"
        case .git: "Git"
        case .terminal: "Terminal"
        case .snippets: "Code Snippets"
        case .completion: "Code Completion"
        case .dictation: "Dictation"
        case .agentWork: "Agents at Work"
        case .languages: "Languages"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .projects: "folder"
        case .editor: "character.cursor.ibeam"
        case .git: "arrow.triangle.branch"
        case .terminal: "terminal"
        case .snippets: "curlybraces"
        case .completion: "text.cursor"
        case .dictation: "mic"
        case .agentWork: "bell"
        case .languages: "chevron.left.forwardslash.chevron.right"
        }
    }

    private var keywords: [String] {
        switch self {
        case .general: ["general", "menu bar", "строка меню", "appearance", "theme", "dark", "light", "launch", "login", "updates", "dock", "diagnostics",
                        "основные", "общие", "тема", "оформление", "запуск", "обновления", "диагностика"]
        case .agentWork: ["agents", "notifications", "send", "queue", "subtask", "approval", "permission", "floating window",
                          "агенты", "уведомления", "отправка", "очередь", "подзадача", "разрешение", "плавающее окно"]
        case .dictation: ["language", "dictation", "microphone", "glossary", "speech", "язык", "диктовка", "микрофон", "глоссарий", "речь"]
        case .projects: ["files panel", "панель файлов", "panels", "sidebar", "chat history", "calls", "servers", "containers", "sandbox",
                         "панели", "боковая панель", "история чатов", "звонки", "серверы", "контейнеры", "песочницы",
                         "projects", "folders", "repositories", "layout", "kanban", "done tasks", "проекты", "папки", "репозитории", "канбан", "готовые задачи"]
        case .editor: ["editor", "font", "tab", "indent", "minimap", "wrap", "folding", "autosave", "save files", "external editor",
                       "keymap", "shortcuts", "jetbrains", "клавиши", "горячие", "раскладка",
                       "редактор", "шрифт", "отступ", "перенос", "сворачивание", "автосохранение", "внешний редактор"]
        case .completion: ["autocomplete", "autocompletion", "автокомплит", "code completion", "suggestions", "inline", "delay", "подсказки", "автодополнение", "задержка"]
        case .snippets: ["code snippets", "templates", "vs code", "сниппеты", "шаблоны"]
        case .terminal: ["terminal", "shell", "zsh", "bash", "font", "терминал", "оболочка", "шрифт"]
        case .git: ["diff", "wrap", "files panel", "перенос", "сравнение", "панель файлов", "git", "fetch", "remotes", "layout", "ide", "compact", "компактная", "раскладка", "гит", "ветки"]
        case .languages: ["languages", "language server", "lsp", "debugger", "go", "dart", "flutter", "swift", "python", "rust", "typescript", "java", "kotlin",
                          "format on save", "plantuml", "diagrams", "форматирование", "диаграммы", "языки", "отладчик", "отладка"]
        }
    }

    private var panelKeywords: [String] {
        #if EDITOR_ONLY
        if self == .editor { return ["files panel", "панель файлов", "sidebar", "боковая панель"] }
        #endif
        return []
    }

    private static let index = Dictionary(uniqueKeysWithValues: shown.map { page in
        (page, [String(localized: page.titleResource).lowercased(), page.rawValue.lowercased()] + page.keywords + page.panelKeywords)
    })

    func matches(_ query: String) -> Bool {
        query.isEmpty || Self.index[self]?.contains { $0.contains(query) } == true
    }

    /// Opens Settings on this page.
    @MainActor func open(with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(rawValue, forKey: Self.key)
        openSettings()
    }
}

#if !EDITOR_ONLY
/// What Settings had and the main window has now, as Setup's pages manage it (the user, 2026-12-13: Settings keeps only
/// the app's own preferences). The search still knows their words and sends the user there.
enum MovedSetting: CaseIterable {
    case models, providers, skills, memory, docker, sandboxes, messengers

    var title: LocalizedStringKey {
        switch self {
        case .models: "Local Models"
        case .providers: "Agents → Providers"
        case .skills: "Agents → Library → Skills"
        case .memory: "Agents → Library → Memory"
        case .docker: "Containers → AI Studio’s Engine"
        case .sandboxes: "Sandboxes → For New Sandboxes"
        case .messengers: "Agents → Messengers"
        }
    }

    private var keywords: [String] {
        switch self {
        case .models: ["local models", "gguf", "llama.cpp", "hugging face", "локальные модели", "локальная модель"]
        case .providers: ["provider", "model", "api key", "keys", "effort", "context", "subagent", "openai", "anthropic", "claude", "deepseek",
                          "openrouter", "codex", "chatgpt", "subscription", "retries", "retry", "compact", "summed up", "steps", "провайдер", "модель", "ключ", "усилие", "контекст", "подписка",
                          "повторы", "сжатие", "субагенты", "шаги"]
        case .skills: ["skills", "skill.md", "навыки"]
        case .memory: ["memory", "notes", "remember", "память", "заметки"]
        case .docker: ["docker", "lima", "engine", "compose", "buildx", "qemu", "докер", "движок"]
        case .sandboxes: ["sandbox", "sbx", "hosts", "environment", "container", "песочниц", "хосты", "окружение", "контейнер"]
        case .messengers: ["messengers", "telegram", "discord", "bot", "мессенджеры", "телеграм", "бот"]
        }
    }

    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return !query.isEmpty && keywords.contains { $0.contains(query) || query.contains($0) }
    }

    /// Opens its page in the main window, on the right part, and steps Settings aside.
    @MainActor func open(with openWindow: OpenWindowAction) {
        let defaults = UserDefaults.standard
        let section: SidebarItem
        switch self {
        case .models: section = .models
        case .providers: section = .providers
        case .skills: section = .library; defaults.set(LibraryPage.Part.skills.rawValue, forKey: LibraryPage.partKey)
        case .memory: section = .library; defaults.set(LibraryPage.Part.memory.rawValue, forKey: LibraryPage.partKey)
        case .docker: section = .containers; defaults.set(true, forKey: ContainersPage.showsEngineKey)
        case .sandboxes: section = .sandboxes; defaults.set(SandboxKind.defaults.rawValue, forKey: SandboxKind.key)
        case .messengers: section = .messengers
        }
        // The window clicked in is Settings; it steps aside for the main window's section, opened if it was closed.
        NSApp.keyWindow?.performClose(nil)
        SidebarItem.show(section, with: openWindow)
    }
}
#endif

/// AI Studio itself: how it looks, whether it has a Dock icon, and its updates.
private struct GeneralSettings: View {
    @AppStorage(DockPresence.defaultsKey) private var hidesFromDock = false
    @AppStorage(SoftwareUpdate.automaticKey) private var checksForUpdates = true
    @AppStorage("glass.level") private var glassLevel = 1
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
                Picker("Toolbar glass", selection: $glassLevel) {
                    Text("Opaque").tag(0)
                    Text("Regular").tag(1)
                    Text("Tinted").tag(2)
                }.pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text("The editor’s colours follow: JetBrains Light or Dark.")
            }
            #if !EDITOR_ONLY
            EngineStartupSection()
            DiagnosticsSection()
            StudioProcessesSection()
            Section {
                Toggle("Hide from the Dock", isOn: $hidesFromDock)
                    .onChange(of: hidesFromDock) { DockPresence.apply() }
            } header: {
                Text("Dock")
            } footer: {
                Text("AI Studio stays in the menu bar; open its window from there.")
            }
            #endif
            Section {
                LaunchAtLoginToggle()
            } header: {
                Text("Startup")
            } footer: {
                #if EDITOR_ONLY
                Text("Opens when you log in to the Mac.")
                #else
                Text("Opens when you log in to the Mac, so automations run on time and messages reach the agents.")
                #endif
            }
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
/// AI suggestions in grey as you type: on or off, and the provider and model that make them — chosen here, by hand.
private struct InlineSuggestionSettings: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage(EditorLanguage.inlineKey) private var isOn = false
    @AppStorage(InlineSuggestions.providerKey) private var provider = ProviderSettings.provider.rawValue
    @AppStorage(InlineSuggestions.modelKey) private var model = ""

    var body: some View {
        Section {
            Toggle("Suggest code as I type", isOn: $isOn)
            if isOn {
                Picker("Provider", selection: $provider) {
                    ForEach(ProviderKind.models) { kind in
                        Text(verbatim: kind.title).tag(kind.rawValue)
                    }
                }
                if provider == ProviderKind.llamaCpp.rawValue {
                    Button("Local Models…") { MovedSetting.models.open(with: openWindow) }
                }
                TextField("Model", text: $model, prompt: Text(verbatim: ProviderKind(rawValue: provider).map(ProviderSettings.model(for:)) ?? ""))
            }
        } header: {
            Text("AI Suggestions")
        } footer: {
            Text("Tab accepts the full suggestion. Control-Option-Right accepts one line. Escape dismisses it. Suggestions send surrounding code to the selected provider and may incur charges.")
        }
    }
}

/// Which notifications AI Studio posts: an agent done or asking, news from trackers. A click opens the task.
private struct NotificationSettings: View {
    @AppStorage("NotifyAgents") private var agents = true
    @AppStorage("NotifyTracker") private var tracker = true

    var body: some View {
        Section {
            Toggle("When an agent finishes or asks", isOn: $agents)
            Toggle("When a tracker brings a new task or comment", isOn: $tracker)
        } header: {
            Text("Notifications")
        } footer: {
            Text("Not for the task you're looking at. A click opens the task; the menu bar icon pulses while agents work and shows a dot while tasks wait for you.")
        }
    }
}

/// How the user works with agents at work: what Send does meanwhile, how a request for a tool reaches them.
private struct AgentWorkSettings: View {
    @AppStorage(MCPPreference.key) private var preferMCP = true
    @AppStorage(WhileWorking.key) private var whileWorking = WhileWorking.add
    @AppStorage(ApprovalStyle.key) private var approvals = ApprovalStyle.notification
    @AppStorage(YARAScan.pathKey) private var yaraPath = ""

    var body: some View {
        Section {
            TextField(text: $yaraPath, prompt: Text(verbatim: "/opt/homebrew/bin/yara")) {
                Text("YARA program")
                Text("yara 4.x or YARA-X yr for the app_yara tool. AI Studio installs nothing; without a path the tool is unavailable.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Inspection")
        }
        Section {
            Picker("Send while an agent works", selection: $whileWorking) {
                ForEach(WhileWorking.allCases) { Text($0.title).tag($0) }
            }
            Picker("An agent asks for a tool", selection: $approvals) {
                ForEach(ApprovalStyle.allCases) { Text($0.title).tag($0) }
            }
            Toggle(isOn: $preferMCP) {
                Text("Check MCP tools first")
                Text("All agents check permitted project tools before using a browser or another method. Checking the catalog does not start services.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Agents at Work")
        } footer: {
            Text("⌥⌘↩ does the other of adding to the work and starting a subtask; a chat has no subtasks, so there the message goes into the work. The floating window takes no focus and stays above other apps; without it, Allow once and Deny are on the notification.")
        }
    }
}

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

#if !EDITOR_ONLY
private struct ProjectPanelSettings: View {
    @AppStorage("ShowsProjectPanel") private var files = true
    @AppStorage("ShowsTaskPanel") private var tasks = true
    @AppStorage("ShowsProjectChat") private var chat = true
    @AppStorage("ShowsChatHistory") private var history = true
    @AppStorage("ShowsMeetingList") private var calls = true
    @AppStorage("ShowsServersPanel") private var hosts = true
    @AppStorage("ShowsSandboxInspector") private var sandbox = true
    @AppStorage("ShowsContainerDetails") private var container = true

    var body: some View {
        Section("Visible panels") {
            Toggle("Project files panel", isOn: $files)
            Toggle("Task details panel", isOn: $tasks)
            Toggle("Project chat in IDE layout", isOn: $chat)
            Toggle("Chat history panel", isOn: $history)
            Toggle("Calls list", isOn: $calls)
            Toggle("Server hosts panel", isOn: $hosts)
            Toggle("Sandbox details panel", isOn: $sandbox)
            Toggle("Container details panel", isOn: $container)
        }
    }
}
#endif

/// How projects' pages are laid out. Their sandboxes' template is on the Sandboxes page; a project's own
/// settings — repositories, environment, team, task sources, hooks — are in its Edit Project.
private struct ProjectsSettings: View {
    @AppStorage(ProjectLayout.key) private var projectLayout = ProjectLayout.unified
    @AppStorage(EditorSettings.Key.filesOnRight) private var filesOnRight = true

    var body: some View {
        Form {
            Section {
                Picker("Layout", selection: Binding(get: { projectLayout.shown }, set: { projectLayout = $0 })) {
                    ForEach(ProjectLayout.offered) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                // The whole layout in one place: it was half here and half under Editor (the check of 2026-12-14).
                Picker("Code", selection: $filesOnRight) {
                    Text("Left, files on the right").tag(true)
                    Text("Right, files on the left").tag(false)
                }
            } header: {
                Text("Project page")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(projectLayout.shown.detail)
                    Text("Also in the View menu and on the project’s bar.")
                }
            }
            #if !EDITOR_ONLY
            ProjectPanelSettings()
            KanbanSection()
            #endif
            Section {
                Text("A project’s repositories, environment, agents, task sources and hooks are set in the project itself: Edit Project on its page.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

#if !EDITOR_ONLY
/// How long done tasks stay on the Kanban; while they are on it, their trackers' items are still followed.
private struct KanbanSection: View {
    @AppStorage(KanbanSettings.keepsDoneDaysKey) private var keepsDoneDays = 0

    var body: some View {
        Section {
            Picker("Remove done tasks", selection: $keepsDoneDays) {
                ForEach(KanbanSettings.offeredDays, id: \.self) { days in
                    Text(Self.title(days)).tag(days)
                }
            }
        } header: {
            Text("Kanban")
        } footer: {
            Text("Counted from a task’s last change. While a done task is on the Kanban, its tracker’s comments still come in and mark it; it goes back to the queue when it is reopened in the tracker or given back to you.")
        }
    }

    private static func title(_ days: Int) -> LocalizedStringKey {
        switch days {
        case 0: "Never"
        case 1: "After a day"
        case 3: "After 3 days"
        case 7: "After a week"
        case 14: "After 2 weeks"
        default: "After 30 days"
        }
    }
}
#endif

/// Open at login, through macOS's own list (System Settings → General → Login Items), which it reads back from.
private struct LaunchAtLoginToggle: View {
    @State private var status: SMAppService.Status?
    @State private var problem: String?

    var body: some View {
        Toggle("Open at login", isOn: Binding(get: { status == .enabled }, set: { want in
            do {
                if want { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
            status = SMAppService.mainApp.status
        }))
        .disabled(status == nil)
        .task {
            status = await Task.detached { SMAppService.mainApp.status }.value
        }
        if status == .requiresApproval {
            Button("Allow in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                .buttonStyle(.link)
        }
        if let problem {
            Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
        }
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
                    .buttonStyle(.glassProminent)
            default:
                Button("Check Now") { Task { await update.check() } }
                    .buttonStyle(.glass)
            }
        } label: {
            Text(verbatim: "\(SoftwareUpdate.shownName) \(SoftwareUpdate.current?.description ?? "—")")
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
    #if EDITOR_ONLY
    @AppStorage("ShowsProjectPanel") private var showsProjectPanel = true
    #endif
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
    @AppStorage(EditorSettings.Key.filesOnRight) private var filesOnRight = true
    @AppStorage(EditorSettings.Key.autoSave) private var autoSave = "off"
    @AppStorage(EditorSettings.Key.autoSaveSeconds) private var autoSaveSeconds = EditorSettings.Defaults.autoSaveSeconds

    @State private var families: [String] = []

    var body: some View {
        Form {

            EditorKeymapSettings()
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
            // AI Studio has the project page's layout in one place, Settings → Projects; the editor has no such page.
            #if EDITOR_ONLY
            Section("Layout") {
                Toggle("Project files panel", isOn: $showsProjectPanel)
                Picker("Code", selection: $filesOnRight) {
                    Text("Left, files on the right").tag(true)
                    Text("Right, files on the left").tag(false)
                }
                .pickerStyle(.radioGroup)
            }
            #endif
            Section("Beside the text") {
                Toggle("Minimap", isOn: $showMinimap)
                Toggle("Code folding", isOn: $showFolding)
            }
            ExternalEditorPreferences()
            Section {
                Picker("Save files", selection: $autoSave) {
                    Text("With ⌘S").tag("off")
                    Text("After a pause in typing").tag("delay")
                    Text("On leaving the window").tag("focus")
                }
                if autoSave == "delay" {
                    Stepper(value: $autoSaveSeconds, in: EditorAutoSave.range) {
                        LabeledContent("Delay, seconds", value: autoSaveSeconds.formatted())
                    }
                }
            } header: {
                Text("Saving")
            } footer: {
                Text("Saved by themselves, files aren't formatted — Format on save works with ⌘S.")
            }

            Section {
                Button("Restore Defaults") {
                    for key in [EditorSettings.Key.fontName, EditorSettings.Key.fontSize, EditorSettings.Key.lineHeight, EditorSettings.Key.letterSpacing,
                                EditorSettings.Key.tabWidth, EditorSettings.Key.indentWithTabs, EditorSettings.Key.wrapLines, EditorSettings.Key.showMinimap,
                                EditorSettings.Key.showFolding, EditorSettings.Key.showInvisibles, EditorSettings.Key.columnGuide, EditorSettings.Key.bracketEmphasis,
                                EditorSettings.Key.autoSave, EditorSettings.Key.autoSaveSeconds] {
                        UserDefaults.standard.removeObject(forKey: key)
                    }
                }
            } footer: {
                Text("Open files change at once.")
            }
        }
        .formStyle(.grouped)
        .task { families = await FontChoices.shared.value }
        .onChange(of: autoSave) { FileBuffer.updateAutoSave() }
        .onChange(of: autoSaveSeconds) { FileBuffer.updateAutoSave() }
    }
}

private struct ExternalEditorPreferences: View {
    @AppStorage(ExternalEditor.key) private var externalEditor = ""
    @State private var editors: [ExternalEditor.App] = []

    var body: some View {
        Section {
            Picker("Open files in", selection: $externalEditor) {
                Text("Only AI Studio").tag("")
                Text("macOS default").tag(ExternalEditor.system)
                if !externalEditor.isEmpty && externalEditor != ExternalEditor.system && !editors.contains(where: { $0.id == externalEditor }) {
                    Text(verbatim: externalEditor).tag(externalEditor)
                }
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
            .task {
                let apps = await Task.detached(priority: .userInitiated) { ExternalEditor.installed }.value
                if !Task.isCancelled { editors = apps }
            }
        } header: {
            Text("Another editor")
        } footer: {
            Text("Text files in answers and attachments open in the selected editor. External editors also appear above files and diffs.")
        }
    }
}

private enum FontChoices {
    static let shared = Task.detached(priority: .userInitiated) { EditorSettings.monospacedFamilies }
}

private struct TerminalPreferences: View {
    @AppStorage(EditorSettings.Key.fontSize) private var fontSize = EditorSettings.Defaults.fontSize
    @AppStorage(TerminalSettings.fontNameKey) private var terminalFont = ""
    @AppStorage(TerminalSettings.fontSizeKey) private var terminalSize = 0.0
    @AppStorage(HostTerminal.shellKey) private var terminalShell = ""
    @State private var shells: [String] = []
    @State private var loginShell = ""
    @State private var families: [String] = []

    var body: some View {
        Form {
            Section("Terminal") {
                Picker("Font", selection: $terminalFont) {
                    Text("As in the editor").tag("")
                    Divider()
                    ForEach(families, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                LabeledContent("Size") {
                    HStack {
                        Slider(value: Binding(get: { terminalSize > 0 ? terminalSize : fontSize }, set: { terminalSize = $0 }), in: 9...24, step: 0.5)
                        Text(verbatim: (terminalSize > 0 ? terminalSize : fontSize).formatted(.number.precision(.fractionLength(0...1))) + " pt")
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                Picker("Shell", selection: $terminalShell) {
                    if loginShell.isEmpty { Text("Default").tag("") }
                    else { Text("The account's (\((loginShell as NSString).lastPathComponent))").tag("") }
                    Divider()
                    ForEach(shells, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            Button("Restore Defaults") {
                terminalFont = ""
                terminalSize = 0
                terminalShell = ""
            }
        }
        .formStyle(.grouped)
        .task { families = await FontChoices.shared.value }
        .task {
            let (login, choices) = await Task.detached {
                let login = HostTerminal.loginShell
                return (login, HostTerminal.localShells.filter { $0 != login })
            }.value
            loginShell = login
            shells = choices
        }
    }
}

private struct GitPreferences: View {
    @AppStorage("ShowsGitFilesPanel") private var files = false
    private var wrapping = DiffWrapping()
    @AppStorage(ProjectGit.fetchMinutesKey) private var fetchMinutes = 0

    var body: some View {
        Form {
            CodeGitSettings()
            Section("Git workspace") {
                Toggle("Git files panel", isOn: $files)
                Toggle("Wrap long lines in text diffs", isOn: wrapping.$prose)
                Toggle("Wrap long lines in code diffs", isOn: wrapping.$code)
            }
            Section {
                Picker("Fetch remotes", selection: $fetchMinutes) {
                    Text("By hand").tag(0)
                    Text("Every 5 minutes").tag(5)
                    Text("Every 15 minutes").tag(15)
                    Text("Every hour").tag(60)
                }
            } header: {
                Text("Git")
            } footer: {
                Text("While a project is open, its repositories fetch every remote now and then, so the branches show what is new there.")
            }
        }
        .formStyle(.grouped)
    }
}

/// What comes from each language's tools: formatting through its server, Flutter's hot reload, diagrams.
private struct LanguageSettings: View {
    @AppStorage(ProjectDebugger.hotReloadOnSaveKey) private var hotReloadOnSave = true
    @AppStorage(EditorSettings.Key.formatOnSave) private var formatOnSave = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section {
                InspectionTools()
                Toggle("Format on save", isOn: $formatOnSave)
            } header: {
                Text("Language servers")
            } footer: {
                Text("Completions, definitions and problems come from each language's server on the project's host. Saving formats the file with its server's formatter (gofmt, rustfmt, clang-format…) when this is on.")
            }
            Section {
                #if EDITOR_ONLY
                ReleaseToolRow(label: "PlantUML", updates: ToolUpdates.plantUML, removeTitle: "Remove PlantUML")
                #else
                // AI Studio installs and updates it in its Components window: here only its version and the way
                // there, so it isn't managed in two places (the check of 2026-12-15).
                LabeledContent("PlantUML") {
                    HStack(spacing: 8) {
                        if let installed = ToolUpdates.plantUML.installed {
                            Text(verbatim: "PlantUML \(installed.tag)").foregroundStyle(.secondary)
                        } else {
                            Text("Not installed").foregroundStyle(.secondary)
                        }
                        Button("Components…") {
                            openWindow(id: "components")
                            NSApp.activate()
                        }
                    }
                }
                #endif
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
