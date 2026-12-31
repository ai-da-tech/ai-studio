import BuiltinTools
import OSLog
import Databases
import Environments
import LocalInference
import Secrets
import Store
import StudioArt
import StudioServers
import SwiftUI
import UserNotifications

/// AI Studio, or — as `AIStudio mcp <name>` — one of its own MCP servers on stdin and stdout, without any window; or,
/// as `AIStudio sql-dump <connection file> <script>`, a SQL Server or ClickHouse dump the Databases page runs.
@main
enum StudioEntry {
    static func main() {
        let arguments = CommandLine.arguments
        if (2...3).contains(arguments.count), arguments[1] == "model-host" {
            Task.detached {
                do {
                    print(try await ModelHostRequest.receive(arguments.count == 3 ? arguments[2] : nil))
                    exit(0)
                } catch {
                    print(error.localizedDescription)
                    exit(1)
                }
            }
            dispatchMain()
        }
        if arguments.count > 2, arguments[1] == "mcp" {
            Task.detached {
                exit(await StudioServers.run(Array(arguments.dropFirst(2))))
            }
            dispatchMain()
        }
        if arguments.count > 1, arguments[1] == "sql-dump" {
            Task.detached {
                exit(await SQLScriptDump.run(Array(arguments.dropFirst(2))))
            }
            dispatchMain()
        }
        StudioApp.main()
    }
}

struct StudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(Text(verbatim: "AIStudio"), id: "main") {
            MainWindow(projects: appDelegate.projects, workspaces: appDelegate.workspaces, chats: appDelegate.chats, automations: appDelegate.automations, calls: appDelegate.calls, serverJobs: appDelegate.serverJobs, history: appDelegate.history)
        }
        .defaultSize(width: 1240, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                AboutButton()
                Divider()
                CheckForUpdatesButton()
                ComponentsButton()
            }
            CommandGroup(before: .windowList) {
                SimulatorButton()
                Divider()
            }
            FileCommands()
            NavigateCommands()
            CodeGitCommands()
            ProjectLayoutCommands()
            PreviewCommands()
            TreeCommands()
        }

        // A project's Tasks or Code in a window of its own, to put on another desktop; File → Open … in New Window or
        // the menu of Tasks or Code at the project's bottom.
        WindowGroup(id: "project", for: ProjectWindowTarget.self) { $target in
            ProjectWindow(target: target, projects: appDelegate.projects, workspaces: appDelegate.workspaces)
        }
        .defaultSize(width: 1100, height: 760)
        .windowResizability(.contentMinSize)
        Window("Application Inspector", id: "app-inspector") {
            AppInspectionView()
        }
        .defaultSize(width: 940, height: 620)

        Window("About", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        Window("Software Update", id: "updates") {
            SoftwareUpdateView(update: appDelegate.softwareUpdate)
        }
        .windowResizability(.contentSize)

        Window("Simulator", id: "simulator") {
            SimulatorWindow()
        }
        .defaultSize(width: 460, height: 900)

        Window("Components", id: "components") {
            ComponentsView(setup: .shared)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
        }
        // Large enough to read every page, and as large as one likes: JetBrains' settings are a big window.
        .defaultSize(width: 1180, height: 800)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            StatusMenu()
        } label: {
            MenuBarGlyph(pulse: appDelegate.pulse)
        }
    }
}

/// "Components…" in the app menu: the programs AI Studio installs from their releases.
private struct ComponentsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Components…") {
            openWindow(id: "components")
            NSApp.activate()
        }
    }
}

/// Window → Simulator: a simulator's screen, live, to watch an agent and take over.
private struct SimulatorButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Simulator") {
            openWindow(id: "simulator")
            NSApp.activate()
        }
        .keyboardShortcut("y", modifiers: [.command, .shift])
    }
}

/// The menu bar menu: what AI Studio is doing, then the ways in.
private struct StatusMenu: View {
    // Native menus size every row to the longest title, including pasted line breaks.
    private static func menuTitle(_ text: String, width: CGFloat = 300) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let font = NSFont.menuFont(ofSize: 0)
        func fits(_ value: String) -> Bool {
            (value as NSString).size(withAttributes: [.font: font]).width <= width
        }
        guard !fits(line) else { return line }
        var result = ""
        for character in line {
            guard fits(result + String(character) + "…") else { break }
            result.append(character)
        }
        return result + "…"
    }

    /// The MCP servers connected in the projects open now, by name, and whether Xcode's bridge is one.
    static func connectedServers(_ workspaces: TaskWorkspaces) -> (names: [String], xcode: Bool) {
        var names: [String] = []
        var xcode = false
        for workspace in workspaces.workspaces.values {
            for server in workspace.mcp.servers {
                guard case .connected = workspace.mcp.statuses[server.name] else { continue }
                if !names.contains(server.name) { names.append(server.name) }
                if server.isXcodeBridge { xcode = true }
            }
        }
        return (names.sorted(), xcode)
    }

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private typealias Item = KanbanSettings.Family<Project>

    @ViewBuilder private func familyButton(_ item: Item, symbol: String) -> some View {
        let children = item.members.filter { $0.id != item.task.id }
        let familySymbol = item.hasApproval ? "hand.raised.fill" : symbol
        if children.isEmpty {
            taskButton((item.project, item.task), symbol: familySymbol)
        } else {
            Menu {
                taskButton((item.project, item.task), symbol: item.approvalIDs.contains(item.task.id) ? "hand.raised.fill" : symbol)
                Divider()
                ForEach(children) { child in
                    taskButton((item.project, child), symbol: item.approvalIDs.contains(child.id) ? "hand.raised.fill"
                               : child.status == .waiting ? "checkmark.circle.fill" : "play.fill")
                }
            } label: {
                Label { Text(verbatim: Self.menuTitle(item.task.title, width: 200) + " — " + Self.menuTitle(item.project.name, width: 110)) }
                    icon: { Image(systemName: familySymbol) }
            }
        }
    }

    private func taskButton(_ item: (project: Project, task: ProjectTask), symbol: String) -> some View {
        let task = item.task
        let context = item.project.name + (task.assignee.map { " · @\($0)" } ?? "")
        let title = (task.source.label.map { $0 + " · " } ?? "") + task.title
        return Button {
            SidebarItem.open(.task(item.project.id, task.id), with: openWindow)
        } label: {
            Label {
                Text(verbatim: Self.menuTitle(title, width: 200) + " — " + Self.menuTitle(context, width: 110))
            } icon: {
                Image(systemName: symbol)
            }
        }
        .help(Text(verbatim: title + " — " + context))
    }

    @ViewBuilder private func taskGroup(_ items: [Item], title: LocalizedStringKey, symbol: String) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items.prefix(3), id: \.task.id) { familyButton($0, symbol: symbol) }
                if items.count > 3 {
                    Menu("And \(items.count - 3) more", systemImage: "ellipsis.circle") {
                        ForEach(items.dropFirst(3), id: \.task.id) { familyButton($0, symbol: symbol) }
                    }
                }
            }
        }
    }

    var body: some View {
        Button("New Chat", systemImage: "plus.bubble") {
            SidebarItem.open(.newChat, with: openWindow)
        }
        if let calls = AppDelegate.current?.calls {
            Button {
                calls.toggle()
                AppDelegate.current?.callWatcher?.showForRecording()
            } label: {
                switch calls.state {
                case .idle: Label("Record a Call", systemImage: "phone.and.waveform")
                case .starting: Label("Starting…", systemImage: "record.circle")
                case .recording: Label("Stop Recording the Call", systemImage: "stop.circle.fill")
                case .stopping: Label("Stopping…", systemImage: "stop.circle")
                }
            }
            .disabled(calls.state == .starting || calls.state == .stopping)
        }
        Button("Add Project…", systemImage: "folder.badge.plus") {
            SidebarItem.open(.addProject, with: openWindow)
        }
        if let app = AppDelegate.current {
            let items = AgentActivity.families(projects: app.projects, workspaces: app.workspaces)
            let waiting = items.filter { !$0.runningOnly }
            let running = items.filter(\.runningOnly)
            if items.isEmpty {
                Divider()
                Text("No agents running")
            }
            taskGroup(waiting, title: "Waiting for you: \(waiting.count)", symbol: "checkmark.circle.fill")
            taskGroup(running, title: "Working now: \(running.count)", symbol: "play.fill")
            // What else runs for the agents now: the projects' MCP servers that are connected. Xcode's bridge puts a
            // hammer of its own in the menu bar, Xcode's and not to be renamed: said here what it is (the user,
            // 2026-12-16: "write what it does and what is going on").
            let connected = StatusMenu.connectedServers(app.workspaces)
            if !connected.names.isEmpty {
                Divider()
                Menu("MCP Servers (\(connected.names.count))", systemImage: "server.rack") {
                    ForEach(connected.names, id: \.self) { name in
                        Text(verbatim: Self.menuTitle(name)).help(Text(verbatim: name))
                    }
                    if connected.xcode {
                        Divider()
                        Text("Xcode hammer: builds, tests and previews")
                    }
                }
            }
        }
        Divider()
        Button("Open AI Studio", systemImage: "macwindow") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Settings…", systemImage: "gearshape") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit AI Studio", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The running app's delegate, for App Intents.
    private(set) static weak var current: AppDelegate?
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let chats: ChatList
    let softwareUpdate = SoftwareUpdate.shared
    let automations: Automations
    /// Calls: recorded, hinted, summed up, made tasks.
    let calls: CallRecorder
    /// Offers to record a call when one starts, and shows the call's assistant panel; made at launch, after `calls`.
    private(set) var callWatcher: CallWatcher?
    let serverJobs: ServerJobs
    /// Full-text search over past chats and tasks.
    let history: HistorySearch?
    /// The menu bar icon's state: pulsing while agents work, marked while tasks wait.
    let pulse = MenuBarPulse()

    override init() {
        ProviderSettings.migrateLocalPreferences()
        do {
            #if DEBUG
            // `-StudioDemo YES` works on a database in memory with a sample project and task, for screenshots
            // that leave the real one alone.
            let database = UserDefaults.standard.bool(forKey: "StudioDemo") ? try Self.demoDatabase() : try StudioDatabase(url: StudioDatabase.defaultURL)
            #else
            let database = try StudioDatabase(url: StudioDatabase.defaultURL)
            #endif
            projects = ProjectList(database: database)
            workspaces = TaskWorkspaces(store: database.tasks, usage: database.usage, vault: database.vault)
            chats = ChatList(store: database.chats)
            chats.usage = database.usage
            automations = Automations(store: database.automations, projects: projects, workspaces: workspaces, chats: chats)
            serverJobs = ServerJobs(store: database.serverJobs)
            calls = CallRecorder(store: database.meetings)
            history = database.history
            MemoryBook.store = database.memory
            _ = AgentLimitsStore.shared
            // Secrets saved before they went to the keychain move there once.
            _ = try? database.projects.moveSecretsToVault()
        } catch {
            projects = ProjectList(database: nil, openError: String(localized: "Can't open AI Studio's database: \(error.localizedDescription)"))
            workspaces = TaskWorkspaces(store: nil, vault: KeychainVault())
            chats = ChatList(store: nil)
            automations = Automations(store: nil, projects: projects, workspaces: workspaces, chats: chats)
            serverJobs = ServerJobs(store: nil)
            calls = CallRecorder(store: nil)
            history = nil
        }
        super.init()
        workspaces.projects = { [weak projects] in projects?.projects ?? [] }
        MessengerService.shared.workspaces = workspaces
        Self.current = self
        workspaces.saveProject = { [projects] in projects.update($0) }
        #if DEBUG
        // The demo leaves the keychain alone: a new build would make macOS ask for access. Its secrets come from
        // `STUDIO_SECRET_<account>` variables, such as `STUDIO_SECRET_api-key.deepSeek`, and stay in memory.
        if UserDefaults.standard.bool(forKey: "StudioDemo") {
            let prefix = "STUDIO_SECRET_"
            let secrets = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix(prefix) && !$0.value.isEmpty }
            KeychainSecret.keepInMemory(Dictionary(uniqueKeysWithValues: secrets.map { (String($0.key.dropFirst(prefix.count)), $0.value) }))
        }
        #endif
        // AI Studio's secrets are read once, here, off the main thread: views only ask whether one is saved.
        SecretPresence.shared.preload()
    }

    /// Opens the main window, closed or not, and brings AI Studio forward: a notification's click.
    var openWindowAction: OpenWindowAction?

    func openMainWindow() {
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindowAction?(id: "main")
        }
        NSApp.activate()
    }

    private var memoryPressure: DispatchSourceMemoryPressure?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler {
            Thumbnails.cache.removeAllObjects()
        }
        pressure.activate()
        memoryPressure = pressure
        MainLoopDiagnostics.install()
        Task.detached(priority: .utility) { _ = SimulatorTools.isAvailable }
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        ApprovalDesk.register()
        InlineSuggestions.install()
        pulse.start(projects: projects, workspaces: workspaces)
        // Writing to a program that has quit — an adapter, an MCP server, sbx — fails with EPIPE instead of
        // ending AI Studio.
        signal(SIGPIPE, SIG_IGN)
        softwareUpdate.checkInBackground()
        PackLibrary.shared.startAutoUpdates()
        ToolUpdates.llama.checkInBackground()
        ToolUpdates.plantUML.checkInBackground()
        ToolUpdates.lima.checkInBackground()
        ToolUpdates.compose.checkInBackground()
        ToolUpdates.buildx.checkInBackground()
        ToolUpdates.axe.checkInBackground()
        // Calls are back (the user, 2026-12-16): a call starting is offered to be recorded, and one being recorded
        // shows its assistant panel, however it was started.
        let watcher = CallWatcher(calls: calls)
        callWatcher = watcher
        calls.stateChanged = { [weak watcher] in watcher?.update() }
        watcher.start()
        let isDemo = UserDefaults.standard.bool(forKey: "StudioDemo") || UserDefaults.standard.string(forKey: "StudioSection") != nil
        let managesEngines = !isDemo && Bundle.main.bundleIdentifier?.hasSuffix(".check") != true
        if managesEngines, EngineStartup.sandboxes.automatic() {
            sandboxLaunch = Task {
                _ = await SandboxManager.startAll()
                if !Task.isCancelled { await SandboxesModel.shared.refresh() }
            }
        }
        if UserDefaults.standard.bool(forKey: DockPresence.defaultsKey) { DockPresence.apply() }
        if AppTheme.current != .system { AppTheme.apply() }
        #if DEBUG
        // A copy started for a screenshot leaves the real one's bot alone.
        let isScreenshotCopy = UserDefaults.standard.bool(forKey: "StudioDemo") || UserDefaults.standard.string(forKey: "StudioSection") != nil
        if !isScreenshotCopy {
            MessengerService.shared.startAll()
            installComponents(startEngines: managesEngines)
        }
        #else
        MessengerService.shared.startAll()
        installComponents(startEngines: managesEngines)
        #endif
        #if DEBUG
        // `-StudioAppearance light|dark` overrides the system appearance, to check both themes.
        switch UserDefaults.standard.string(forKey: "StudioAppearance") {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        // `-StudioLogKeys YES` prints which view each key goes to, for finding what takes the arrow keys.
        if UserDefaults.standard.bool(forKey: "StudioLogKeys") {
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let responder = event.window?.firstResponder
                FileHandle.standardError.write(Data("key \(event.keyCode) → \(responder.map { String(describing: type(of: $0)) } ?? "nil") key window \(NSApp.keyWindow != nil)\n".utf8))
                return event
            }
        }
        // `-StudioAddProject <folder>` adds a project at launch, so the sidebar and project page can be checked
        // without the folder panel.
        if let folder = UserDefaults.standard.string(forKey: "StudioAddProject") {
            let url = URL(filePath: (folder as NSString).expandingTildeInPath)
            // With `-StudioDemo YES` the project takes the folder's .mcp.json servers too, as the Edit Project
            // sheet imports them: the test databases' page, shown on a database in memory.
            if var project = projects.addLocal(folder: url), UserDefaults.standard.bool(forKey: "StudioDemo"),
               let data = try? Data(contentsOf: url.appending(path: ".mcp.json")) {
                project.mcpServers = MCPServerConfig.servers(inConfig: data)
                _ = projects.update(project)
            }
        }
        #endif
    }

    private var sandboxLaunch: Task<Void, Never>?

    private func installComponents(startEngines: Bool) {
        Task {
            await ComponentSetup.shared.install()
            guard startEngines else { return }
            async let native: Void = ContainerService.shared.startAtLaunch()
            async let intel: Void = ContainerService.intel.startAtLaunch()
            _ = await (native, intel)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let stopping = workspaces.workspaces.values.flatMap { $0.stopProjectProcesses() }
        LocalEngine.llama.stop()
        #if DEBUG
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "StudioDemo") || defaults.string(forKey: "StudioSection") != nil
            || Bundle.main.bundleIdentifier?.hasSuffix(".check") == true { return .terminateNow }
        #endif
        ContainerService.shared.beginShutdown()
        ContainerService.intel.beginShutdown()
        DockerSandboxes.beginShutdown()
        sandboxLaunch?.cancel()
        SandboxKeepAlive.shared.releaseAll()
        let quit = QuitReply()
        Task {
            for task in stopping { await task.value }
            async let native: Void = ContainerService.shared.stopForQuit()
            async let intel: Void = ContainerService.intel.stopForQuit()
            await DockerSandboxes.waitForLaunch()
            await sandboxLaunch?.value
            await IsolatedPlaces.stopEngines()
            _ = await (native, intel)
            quit.send()
        }
        Task {
            try? await Task.sleep(for: .seconds(90))
            quit.send()
        }
        return .terminateLater
    }

    #if DEBUG
    private static func demoDatabase() throws -> StudioDatabase {
        let database = try StudioDatabase()
        // `-StudioDemoFolder <path>` makes the demo project another folder, such as a large repository to scroll.
        let folder = UserDefaults.standard.string(forKey: "StudioDemoFolder") ?? "~/Sources/ai-da/ai-studio"
        let project = try database.projects.addLocal(folder: URL(filePath: (folder as NSString).expandingTildeInPath))
        var configured = project
        configured.agentIDs = ["default", "lead", "dev", "review"]
        configured.roleSkills["default"] = RoleSkills(shared: .picked, picked: ["debugging", "committing"], own: [
            OwnSkill(name: "committing", description: "Commits in this project: one commit per task, its key first.", instructions: "Write `KEY: what changed`."),
            OwnSkill(name: "ansible-deploy", description: "Rolling a change out to stage with Ansible.", instructions: "Run `ansible-playbook site.yml --check --diff` first and show the diff."),
        ])
        let editor = ((("~/Sources/ai-da/ai-editor") as NSString).expandingTildeInPath)
        // Only when it is checked out here: a folder that isn’t there shows as an error on every Git page.
        if UserDefaults.standard.string(forKey: "StudioDemoFolder") == nil, FileManager.default.fileExists(atPath: editor) {
            configured.repositories.append(ProjectRepository(name: "ai-editor", source: .folder(path: editor), path: editor))
        }
        // `-StudioDemoTeam YES` gives the demo project the ladder of subagents.
        if UserDefaults.standard.bool(forKey: "StudioDemoTeam") {
            configured.team = TeamTemplate.ladder.agents
        }
        // `-StudioDemoEngines YES` runs the demo project's @dev on an engine of the project's own.
        if UserDefaults.standard.bool(forKey: "StudioDemoEngines") {
            configured.engines["dev"] = AgentEngine(provider: ProviderKind.deepSeek.rawValue, effort: "")
        }
        // `-StudioDemoSandbox <name>` runs the demo project in that sbx sandbox, to check its network views.
        if UserDefaults.standard.string(forKey: "StudioDemoSandbox") != nil { configured.environment = .sandbox(kit: "shell") }
        // `-StudioDemoPostgres postgres://user:password@host:port/database` connects AI Studio's own SQL server
        // to that database, for the Databases page.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoPostgres"), let url = URLComponents(string: address) {
            configured.mcpServers.append(MCPServerConfig(name: "postgres", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"],
                env: ["POSTGRES_HOST": url.host ?? "127.0.0.1", "POSTGRES_PORT": String(url.port ?? 5432),
                      "POSTGRES_DATABASE": String(url.path.dropFirst()), "POSTGRES_USER": url.user ?? "postgres",
                      "POSTGRES_PASSWORD": url.password ?? ""])))
        }
        // `-StudioDemoMySQL mysql://…`, `-StudioDemoClickHouse http://…` and `-StudioDemoRedis redis://host:port[,…]` do
        // the same for those, with their servers' settings.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoMySQL"), let url = URLComponents(string: address) {
            configured.mcpServers.append(MCPServerConfig(name: "mysql", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"],
                env: ["MYSQL_HOST": url.host ?? "127.0.0.1", "MYSQL_PORT": String(url.port ?? 3306), "MYSQL_DATABASE": String(url.path.dropFirst()),
                      "MYSQL_USER": url.user ?? "root", "MYSQL_PASSWORD": url.password ?? ""])))
        }
        // `-StudioDemoMSSQL mssql://user:password@host:port/database` does the same for SQL Server.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoMSSQL"), let url = URLComponents(string: address) {
            configured.mcpServers.append(MCPServerConfig(name: "mssql", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"],
                env: ["MSSQL_HOST": url.host ?? "127.0.0.1", "MSSQL_PORT": String(url.port ?? 1433), "MSSQL_DATABASE": String(url.path.dropFirst()),
                      "MSSQL_USER": url.user ?? "sa", "MSSQL_PASSWORD": url.password ?? ""])))
        }
        if let address = UserDefaults.standard.string(forKey: "StudioDemoClickHouse"), let url = URLComponents(string: address) {
            configured.mcpServers.append(MCPServerConfig(name: "clickhouse", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"],
                env: ["CLICKHOUSE_HOST": url.host ?? "127.0.0.1", "CLICKHOUSE_PORT": String(url.port ?? 8123), "CLICKHOUSE_DATABASE": String(url.path.dropFirst()),
                      "CLICKHOUSE_USER": url.user ?? "default", "CLICKHOUSE_PASSWORD": url.password ?? "", "CLICKHOUSE_SECURE": url.scheme == "https" ? "true" : "false"])))
        }
        // Several Redis servers, comma-separated, are "redis", "redis-2" and on.
        for (index, address) in (UserDefaults.standard.string(forKey: "StudioDemoRedis") ?? "").split(separator: ",").enumerated() {
            guard let url = URLComponents(string: String(address)) else { continue }
            configured.mcpServers.append(MCPServerConfig(name: index == 0 ? "redis" : "redis-\(index + 1)", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "redis"],
                env: ["REDIS_HOST": url.host ?? "127.0.0.1", "REDIS_PORT": String(url.port ?? 6379)])))
        }
        // `-StudioDemoS3 http://key:secret@host:port` gives it AWS's API server for an S3 there.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoS3"), let url = URLComponents(string: address) {
            configured.mcpServers.append(MCPServerConfig(name: "s3", transport: .stdio(
                command: "uvx", args: ["awslabs.aws-api-mcp-server@latest"],
                env: ["AWS_ACCESS_KEY_ID": url.user ?? "", "AWS_SECRET_ACCESS_KEY": url.password ?? "",
                      "AWS_ENDPOINT_URL_S3": "\(url.scheme ?? "http")://\(url.host ?? "127.0.0.1"):\(url.port ?? 9000)", "AWS_REGION": "us-east-1"])))
        }
        // `-StudioDemoRabbit http://user:password@host:15672` gives it Amazon MQ's RabbitMQ server, allowed changes.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoRabbit") {
            configured.mcpServers.append(MCPServerConfig(name: "rabbitmq", transport: .stdio(
                command: "uvx", args: ["amq-mcp-server-rabbitmq@latest", "--v4", "--allow-mutative-tools"],
                env: ["RABBITMQ_MANAGEMENT_ENDPOINT": address])))
        }
        // `-StudioDemoKafka host:port` gives it AI Studio's own Kafka server for a cluster there, producing allowed;
        // `-StudioDemoSchemaRegistry http://host:port` adds the schema registry.
        if let brokers = UserDefaults.standard.string(forKey: "StudioDemoKafka") {
            var env = ["BOOTSTRAP_SERVERS": brokers, "KAFKA_ALLOW_WRITES": "true"]
            env["SCHEMA_REGISTRY_ENDPOINT"] = UserDefaults.standard.string(forKey: "StudioDemoSchemaRegistry")
            configured.mcpServers.append(MCPServerConfig(name: "kafka", transport: .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "kafka"], env: env)))
        }
        // `-StudioDemoVault http://host:port` gives it AI Studio's Vault server there with the token of
        // `-StudioDemoVaultToken` (the test Vault's dev root token), writes allowed with `-StudioDemoVaultWrites YES`.
        if let address = UserDefaults.standard.string(forKey: "StudioDemoVault") {
            var env = ["VAULT_ADDR": address, "VAULT_AUTH_METHOD": "token"]
            env["VAULT_TOKEN"] = UserDefaults.standard.string(forKey: "StudioDemoVaultToken")
            if UserDefaults.standard.bool(forKey: "StudioDemoVaultWrites") { env["VAULT_ALLOW_WRITES"] = "true" }
            configured.mcpServers.append(MCPServerConfig(name: "vault", transport: .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "vault"], env: env)))
        }
        // `-StudioDemoKube context,context` gives the demo project the Kubernetes server for those contexts (or one per
        // `name=context;…`); `-StudioDemoKubeChanges YES` lets them change (READ_ONLY_MODE=false): only the test k3s.
        if let contexts = UserDefaults.standard.string(forKey: "StudioDemoKube") {
            // `name=context;name=context` gives a server of its own to each, as a project with several clusters has
            // them (lime: "ru - k2 k8s test", "ru - k2 k8s prod"…), read-only unless changes are allowed.
            let named = contexts.contains("=")
                ? contexts.split(separator: ";").compactMap { pair -> (String, String)? in
                    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    return parts.count == 2 ? (parts[0], parts[1]) : nil
                }
                : [("kubernetes", contexts)]
            for (name, allowed) in named {
                var env = ["KUBE_CONTEXTS_ALLOWED": allowed]
                if UserDefaults.standard.bool(forKey: "StudioDemoKubeChanges") { env["READ_ONLY_MODE"] = "false" }
                // `-StudioDemoKubeConfig path`: another kubeconfig, as the test k3s's (scripts/test-kubernetes).
                if let path = UserDefaults.standard.string(forKey: "StudioDemoKubeConfig") { env["KUBECONFIG"] = path }
                configured.mcpServers.append(MCPServerConfig(name: name, transport: .stdio(command: "k8s-mcp", args: ["stdio"], env: env)))
            }
        }
        // `-StudioDemoMongo mongodb://host:port` connects AI Studio's own MongoDB server to that database.
        // `-StudioDemoPacks acme,infra` links those packs (with `-StudioPacksFolder` for a folder of the demo's own).
        if let packs = UserDefaults.standard.string(forKey: "StudioDemoPacks") {
            configured.packs = packs.split(separator: ",").map(String.init)
        }
        if let address = UserDefaults.standard.string(forKey: "StudioDemoMongo") {
            configured.mcpServers.append(MCPServerConfig(name: "mongo", transport: .stdio(
                command: MCPServerConfig.builtinCommand, args: ["mcp", "mongodb"], env: ["MDB_MCP_CONNECTION_STRING": address,
                       // `-StudioDemoMongoChanges YES` lets the page change it, as with a test server.
                       "MDB_MCP_READ_ONLY": UserDefaults.standard.bool(forKey: "StudioDemoMongoChanges") ? "false" : "true"])))
        }
        if let jira = UserDefaults.standard.string(forKey: "StudioDemoJira") {
            configured.mcpServers.append(MCPServerConfig(name: "atlassian", transport: .stdio(command: "/usr/bin/false", args: [],
                env: ["JIRA_URL": jira, "JIRA_USERNAME": "me@acme.com", "JIRA_API_TOKEN": "fake-token"])))
        }
        configured.taskSources = [
            TaskSourceConfig(kind: .githubIssues(repository: "ai-da-tech/ai-studio"), labels: ["ai-studio"], handTo: "dev"),
            TaskSourceConfig(kind: .githubPullRequests(repository: "ai-da-tech/ai-studio", waitingFor: .review), handTo: "review"),
            TaskSourceConfig(kind: .githubFailingCI(repository: "ai-da-tech/ai-studio", branch: ""), handTo: "dev"),
            // `-StudioDemoJira http://127.0.0.1:port` turns the Jira source on against a fake Jira there, its token
            // given through an Atlassian server's settings, for the Create in Tracker window.
            UserDefaults.standard.string(forKey: "StudioDemoJira").map { TaskSourceConfig(kind: .jira(site: $0, email: "me@acme.com", jql: "project = SHOP")) }
                ?? TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS"), isEnabled: false),
            TaskSourceConfig(kind: .gitlabMergeRequests(server: "https://gitlab.acme.com", project: "base/shine"), assignee: "andrey", handTo: "review", isEnabled: false),
        ]
        // `-StudioDemoRename "mongo=ru - mongo test;postgres=ru - pg prod"` names the servers as a project such as lime
        // has them, for the environment tags their names give.
        for pair in (UserDefaults.standard.string(forKey: "StudioDemoRename") ?? "").split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, let index = configured.mcpServers.firstIndex(where: { $0.name == parts[0] }) {
                configured.mcpServers[index].name = parts[1]
            }
        }
        try database.projects.update(configured)
        let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "Cancel stops the whole process group", details: """
            When an agent's task is cancelled, **ProcessRunner** must stop the command at once and every process it started; output for the model is clipped at `20 KB`.

            ## How to check

            | Command | Children | Stopped in |
            | --- | --- | --- |
            | `sleep 100` | 0 | 0.1 s |
            | `make -j8` | 8 | 0.3 s |

            1. Start a long command and press **Stop**.
            2. Check that no process is left:
               - `pgrep -g <group>` finds nothing.

            ```sh
            pgrep -g "$PGID" || echo "none left"
            ```

            [Process groups](https://developer.apple.com/documentation/kernel) · https://github.com/ai-da-tech/ai-studio/issues/12
            """))
        try database.tasks.handOff(task.id, to: "dev", note: "")
        try database.tasks.setStatus(.running, of: task.id)
        try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Make cancel stop the whole process group, with tests.", answer: "The command now runs in its own process group: cancelling sends SIGTERM to the group and SIGKILL two seconds later. Output is clipped at 20 KB with a note. Two new tests pass.", steps: ["read_file BuiltinTools/Support.swift", "edit_file BuiltinTools/Support.swift", "edit_file ProcessRunnerTests.swift", "shell swift test"], error: nil,
                                                                                    cost: TurnCost(engine: "Claude · opus · high", inputTokens: 184_200, outputTokens: 3_100))))
        try database.tasks.handOff(task.id, to: "review", note: "Check the diff, especially the output clipping.")
        try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "review", prompt: "Check the diff, especially the output clipping.", answer: "Clipping by bytes in Support.swift:74 can cut a UTF-8 character in half; cut at a character boundary instead.", steps: [], error: nil)))
        try database.tasks.setStatus(.waiting, of: task.id)
        let lead = UserDefaults.standard.bool(forKey: "StudioDemoTeam") ? "lead" : "dev"
        for (agent, model, input, output) in [(lead, "gpt-5", 182_000, 9_400), ("scout", "gpt-5-mini", 64_000, 1_200), ("review", "gpt-5-mini", 21_000, 2_100)] {
            try database.usage.record(UsageRecord(projectID: project.id, taskID: task.id, agentID: agent, provider: "openAI", model: model, inputTokens: input, outputTokens: output))
        }
        let goal = try database.tasks.add(ProjectTask(projectID: project.id, title: "Task sources: GitHub issues", details: "Issues with the label ai-studio become tasks of the project.",
                                                      source: .item(source: configured.taskSources[0].id, reference: "ai-da-tech/ai-studio#42", url: "https://github.com/ai-da-tech/ai-studio/issues/42")))
        try database.tasks.handOff(goal.id, to: "lead", note: "Plan it and see it through.")
        try database.tasks.setStatus(.running, of: goal.id)
        try database.tasks.append(TaskEntry(taskID: goal.id, kind: .movedInTracker(tracker: "Jira", state: "Start Progress → In Progress")))
        try database.tasks.append(TaskEntry(taskID: goal.id, kind: .trackerComment(id: "demo-1", author: "ann", text: "Please keep the label filter case-insensitive.")))
        let source = try database.tasks.add(ProjectTask(projectID: project.id, title: "GitHub issues MCP server", details: "List and watch issues with a label.", parentID: goal.id))
        try database.tasks.handOff(source.id, to: "dev", note: "List and watch issues with a label.")
        try database.tasks.setStatus(.running, of: source.id)
        let settings = try database.tasks.add(ProjectTask(projectID: project.id, title: "Task source settings", details: "Turn sources on per project, with label filters.", parentID: goal.id))
        try database.tasks.handOff(settings.id, to: "review", note: "Check the settings screen.")
        try database.tasks.setStatus(.waiting, of: settings.id)
        // The goal's tokens and its subtasks', for its spend by task.
        // Calls spread over the last 40 minutes, as a real goal's are, the conversation growing with each.
        for (taskID, agent, input, cached) in [(goal.id, "lead", 96_000, 70_000), (source.id, "dev", 640_000, 590_000), (settings.id, "review", 48_000, 30_000)] {
            let calls = agent == "review" ? 3 : 13
            for call in 0..<calls {
                let share = Double(call + 1) / Double(calls * (calls + 1) / 2)
                try database.usage.record(UsageRecord(projectID: project.id, taskID: taskID, agentID: agent, provider: "anthropic", model: "claude-opus-5-5",
                                                      inputTokens: Int(Double(input) * share), outputTokens: Int(Double(input) * share) / 40,
                                                      cachedTokens: Int(Double(cached) * share), cacheWriteTokens: Int(Double(input - cached) * share) / 2,
                                                      at: .now.addingTimeInterval(-2_400 + Double(call * 2_400 / calls) + (agent == "dev" ? 90 : 0))))
            }
        }
        try database.tasks.append(TaskEntry(taskID: goal.id, kind: .turn(agentID: "lead", prompt: "Plan it and see it through.", answer: "Split the goal into two tasks: the GitHub issues server for @dev, and the settings, now with @review.", steps: ["list_files Packages/StudioKit/Sources", "create_task GitHub issues MCP server", "create_task Task source settings"], error: nil)))
        let sessions = try database.tasks.add(ProjectTask(projectID: project.id, title: "Keep sessions in SQLite", details: "Store module: sessions and their turns."))
        // `-StudioDemoDeploy <folder>` adds a second project, the one that deploys, with a task passed on to it.
        if let folder = UserDefaults.standard.string(forKey: "StudioDemoDeploy") {
            var deploy = try database.projects.addLocal(folder: URL(filePath: (folder as NSString).expandingTildeInPath))
            deploy.agentIDs = ["default", "dev"]
            try database.projects.update(deploy)
            let passed = try database.tasks.add(ProjectTask(
                projectID: deploy.id, title: sessions.title,
                details: sessions.handover(projectName: project.name, entries: [], note: "Deploy the sessions branch to stage with site.yml; run --check first."),
                source: .passed(project: project.id, task: sessions.id)
            ))
            try database.tasks.handOff(passed.id, to: "dev", note: "")
            try database.tasks.setStatus(.running, of: passed.id)
            try database.tasks.append(TaskEntry(taskID: sessions.id, kind: .passedOn(project: deploy.id, projectName: deploy.name, task: passed.id, agent: "dev",
                                                                                    note: "Deploy the sessions branch to stage with site.yml; run --check first.", by: "lead")))
        }
        // `-StudioDemoSSH user@host` adds a project on that SSH host, its home folder as the repository.
        if let host = UserDefaults.standard.string(forKey: "StudioDemoSSH") {
            try database.projects.add(Project(
                name: "remote-home", repositories: [ProjectRepository(name: "home", source: .folder(path: "~"), path: "~")],
                environment: .ssh(host: host), agentIDs: ["default", "dev"]
            ))
        }
        try database.tasks.add(ProjectTask(projectID: project.id, title: "Diff review on the files panel", status: .queued))
        // `-StudioDemoLong <n>`: n long answers in each task's history, to time switching between long tasks.
        let long = UserDefaults.standard.integer(forKey: "StudioDemoLong")
        if long > 0 {
            let answer = (1...6).map { part in
                "## Part \(part)\n\n" + (1...8).map { line in "- **Point \(line)**: the `terminalId` of each payment goes to `sbpoperation` as before; the digital rouble's go to their own table, read by the report at \(line):00 — see https://example.com/doc/\(line)." }.joined(separator: "\n")
                    + "\n\nA paragraph that explains it at length, " + String(repeating: "with words that wrap over several lines in the conversation, ", count: 12) + "and ends.\n\n```sh\nselect * from sbpoperation where terminal_id = $1;\n```"
            }.joined(separator: "\n\n")
            for task in try database.tasks.tasks(in: project.id) {
                for index in 0..<long {
                    try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Look at part \(index + 1) again.", answer: answer,
                                                                                      steps: ["read_file a.swift", "shell swift test"], error: nil)))
                }
            }
        }
        let chat = try database.chats.add(Chat(title: "Which SSD for the Mac mini?"))
        try database.chats.append(ChatTurn(chatID: chat.id, agentID: "default", prompt: "Which SSD for the Mac mini?",
            answer: "For a Thunderbolt 5 enclosure, a PCIe 4.0 NVMe drive is the sweet spot: faster ones won’t show their speed through the cable. Two terabytes leave room for Xcode’s caches.",
            steps: ["web_search thunderbolt 5 nvme enclosure"]))
        try database.chats.add(Chat(title: "Russian for “pull request”", createdAt: .now.addingTimeInterval(-3600)))
        var clusterCheck = Automation(
            name: "Morning: the cluster", trigger: .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]), projectID: project.id, agentID: "dev",
            prompt: "What fell over in the cluster overnight — pods restarting, failed jobs, warnings — and why?"
        )
        // A runbook attached, as a user's Markdown file.
        let runbook = URL(filePath: "/tmp/ai-studio-demo/cluster-runbook.md")
        try? FileManager.default.createDirectory(at: runbook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("# Cluster runbook\n- Pods restarting: look at the last OOMKilled.\n".utf8).write(to: runbook)
        clusterCheck.files = [runbook.path(percentEncoded: false)]
        let cluster = try database.automations.add(clusterCheck)
        let morning = try database.automations.add(Automation(
            name: "Plan the day", trigger: .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]), projectID: nil, agentID: "default",
            prompt: "Look at my calendar and reminders for today and say what to do first."
        ))
        let start = Date.now.addingTimeInterval(-7200)
        let agenda = try database.chats.add(Chat(title: morning.name, agentID: morning.agentID, createdAt: start))
        try database.chats.append(ChatTurn(chatID: agenda.id, agentID: morning.agentID, prompt: morning.prompt,
            answer: String(localized: "Review the release notes before the 10 AM meeting. You have an hour free after lunch to prepare the demo."), at: start))
        try database.automations.record(AutomationRun(automationID: morning.id, startedAt: start, outcome: .started, reason: String(localized: "Scheduled"), chatID: agenda.id))
        try database.automations.add(Automation(
            name: "Morning: my tasks", trigger: .daily(hour: 9, minute: 5, weekdays: [2, 3, 4, 5, 6]), projectID: project.id, agentID: "dev",
            prompt: "Which of my tracker's tasks moved since then, and what waits for my review?"
        ))
        try database.automations.add(Automation(
            name: "Focus: deep work", trigger: .shortcut, projectID: nil, agentID: "default",
            prompt: "Mute what can wait and list the two most important things for the next two hours."
        ))
        let nightID = UUID()
        let night = try database.tasks.add(ProjectTask(projectID: project.id, title: "Morning: the cluster", details: "What fell over in the cluster overnight?", source: .automation(id: cluster.id, run: nightID)))
        try database.tasks.handOff(night.id, to: "dev", note: "")
        try database.tasks.append(TaskEntry(taskID: night.id, kind: .turn(agentID: "dev", prompt: "What fell over in the cluster overnight?", answer: "One thing: `billing-worker` restarted 14 times since 02:10 — OOMKilled at its 512 Mi limit while the nightly export ran. The rest is quiet: no failed jobs, two warnings about a slow volume mount on `node-3`.", steps: ["kube_pods billing", "kube_events billing", "kube_logs billing-worker"], error: nil)))
        try database.tasks.setStatus(.done, of: night.id)
        try database.automations.record(AutomationRun(id: nightID, automationID: cluster.id, startedAt: .now.addingTimeInterval(-600), outcome: .started, reason: String(localized: "Scheduled"), taskID: night.id))
        // A call summed up, with the hints it was given, and the tasks it may make.
        var standUp = try database.meetings.add(Meeting(title: "Release planning", startedAt: .now.addingTimeInterval(-5400), locale: "en_US",
                                                        projectID: project.id, topic: "Shipping 2.4 and the billing worker"))
        for (speaker, text, at) in [("others", "Morning. The 2.4 build is green, but billing-worker keeps getting OOMKilled during the nightly export.", 3.0),
                                    ("me", "I saw it: 14 restarts since two. The limit is 512 megabytes, the export needs more.", 11.0),
                                    ("others", "Can we raise it before Friday? And what about the sandbox network page — is the review done?", 19.0),
                                    ("me", "I'll raise the limit to one gigabyte today and leave review comments on the network page by noon.", 27.0),
                                    ("others", "Good. Then Anna writes the release notes and we ship on Friday.", 36.0)] {
            try database.meetings.append(MeetingLine(meetingID: standUp.id, speaker: speaker, text: text, start: at, end: at + 6))
        }
        standUp.endedAt = standUp.startedAt.addingTimeInterval(45)
        standUp.hints = [MeetingHint(text: "**OOMKilled** means the container used more memory than its limit and the kernel stopped it. Say: “The export peaks at about 800 MB; I'll set the limit to 1 Gi and add an alert at 80%.”",
                                     quote: "billing-worker keeps getting OOMKilled", at: standUp.startedAt.addingTimeInterval(14))]
        standUp.summary = "**In short**\nThe 2.4 build is green; billing-worker runs out of memory during the nightly export. Shipping is planned for Friday.\n\n**Decisions**\n- Raise billing-worker's memory limit to 1 Gi.\n- Ship 2.4 on Friday.\n\n**Action items**\n- Me: raise the limit today; review the sandbox network page by noon.\n- Anna: write the release notes."
        try database.meetings.update(standUp)
        // Server jobs, for looking at: one waiting for the night, one that went back.
        var release = ServerJob(name: "Release 2.4 to production", projectID: project.id, server: "staging", folder: "~/deploy",
                                runAt: Calendar.current.date(bySettingHour: 3, minute: 0, second: 0, of: .now.addingTimeInterval(86_400)) ?? .now,
                                deploy: "ansible-playbook -i prod site.yml -e version=2.4", check: "curl -fsS https://shop.example/health",
                                rollback: "ansible-playbook -i prod site.yml -e version=2.3")
        release.scheduler = "systemd"
        release.state = "scheduled"
        try database.serverJobs.save(release)
        var last = ServerJob(name: "Release 2.3.1 to production", projectID: project.id, server: "staging", folder: "~/deploy",
                             runAt: .now.addingTimeInterval(-30_000), deploy: "ansible-playbook -i prod site.yml -e version=2.3.1",
                             check: "curl -fsS https://shop.example/health", rollback: "ansible-playbook -i prod site.yml -e version=2.3")
        last.scheduler = "systemd"
        last.state = "rolledBack"
        last.startedAt = last.runAt
        last.finishedAt = last.runAt.addingTimeInterval(412)
        last.log = "=== deploy · 2026-12-14T00:00:01Z ===\nPLAY RECAP: ok=41 changed=6 failed=0\n=== deploy: exit 0 ===\n=== check 5/5 · 2026-12-14T00:05:10Z ===\ncurl: (22) The requested URL returned error: 502\n=== check 5/5: exit 22 ===\n=== rollback · 2026-12-14T00:05:10Z ===\nPLAY RECAP: ok=41 changed=6 failed=0\n=== rollback: exit 0 ===\n=== check 1/5 · 2026-12-14T00:06:52Z ===\n=== check 1/5: exit 0 ===\n"
        try database.serverJobs.save(last)
        return database
    }
    #endif
}

/// Answers `applicationShouldTerminate` once, whichever comes first: everything stopped, or the time to wait is up.
@MainActor
private final class QuitReply {
    private var sent = false

    func send() {
        guard !sent else { return }
        sent = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

/// Measure busy intervals between run loop checkpoints without a polling timer or recording user content.
@MainActor
private enum MainLoopDiagnostics {
    private static let log = Logger(subsystem: "tech.ai-da.studio", category: "Responsiveness")
    private static var started: SuspendingClock.Instant?

    static func install() {
        let checkpoints: CFRunLoopActivity = [.beforeSources, .beforeWaiting, .afterWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(nil, checkpoints.rawValue, true, 0) { _, activity in
            MainActor.assumeIsolated {
                let now = SuspendingClock.now
                if activity != .afterWaiting, let started {
                    let elapsed = now - started
                    if elapsed >= .milliseconds(250) {
                        let time = elapsed.components
                        let ms = time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000
                        log.warning("Main run loop busy for \(ms, privacy: .public) ms")
                    }
                }
                started = activity == .beforeWaiting || activity == .exit ? nil : now
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}
