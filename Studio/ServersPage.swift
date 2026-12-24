import AppKit
import Environments
import Observation
import Secrets
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// A server the file manager can open: a Host of `~/.ssh/config`, or a project's SSH host with its login.
struct ServerEntry: Hashable, Identifiable {
    let name: String
    let login: SSHLogin?
    /// The project it comes from, if any.
    let project: String?
    /// Where it goes, as user@address:port, when that says more than its name.
    var detail: String?
    var id: String { name }
}

/// The servers, and one browser for each opened.
@MainActor
@Observable
final class ServersModel {
    var selection: String?
    private var browsers: [String: ServerBrowser] = [:]
    private struct Config: Sendable {
        var names: [String] = []
        var details: [String: (address: String?, user: String?, port: Int?)] = [:]
        var editable: Set<String> = []
        var passwords: Set<String> = []
    }
    private var snapshot = Config()

    func refreshConfig() async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        let next = await Self.readConfig()
        guard !Task.isCancelled else { return }
        snapshot = next
    }

    @concurrent private static func readConfig() async -> Config {
        let text = (try? String(contentsOf: SSHConfigFile.url, encoding: .utf8)) ?? ""
        return Config(names: ProjectSetupCatalog.sshHosts(config: text),
                      details: ProjectSetupCatalog.sshHostDetails(config: text),
                      editable: SSHConfigFile.singleHostNames(in: text),
                      passwords: Set(UserDefaults.standard.stringArray(forKey: passwordHostsKey) ?? []))
    }

    func hasBlock(_ name: String) -> Bool { snapshot.editable.contains(name) }

    func servers(projects: [Project]) -> [ServerEntry] {
        // This Mac first, always: its files and processes are as much the page's as a server's.
        var found = [ServerEntry(name: ServerBrowser.thisMac, login: nil, project: nil)]
        #if DEBUG
        // A demo copy never lists, and so never reaches, the user's own hosts: made-up ones in their place.
        if UserDefaults.standard.bool(forKey: "StudioDemo") {
            return found + [ServerEntry(name: "staging", login: nil, project: nil, detail: "deploy@staging.invalid:22"),
                            ServerEntry(name: "build-box", login: nil, project: nil, detail: "ci@build-box.invalid")]
        }
        #endif
        let config = snapshot.details
        var seen = Set([ServerBrowser.thisMac])
        func detail(_ host: String, user: String?, port: Int?) -> String? {
            let known = config[host]
            let address = known?.address ?? host
            let user = user ?? known?.user
            let port = port ?? known?.port
            let text = (user.map { "\($0)@" } ?? "") + address + (port.map { ":\($0)" } ?? "")
            return text == host ? nil : text
        }
        for project in projects {
            if case .ssh(let host, let login) = project.environment, seen.insert(host).inserted {
                found.append(ServerEntry(name: host, login: login, project: project.name, detail: detail(host, user: login?.user, port: login?.port)))
            }
        }
        for host in snapshot.names where seen.insert(host).inserted {
            let login = snapshot.passwords.contains(host) ? SSHLogin(method: .password) : nil
            found.append(ServerEntry(name: host, login: login, project: nil, detail: detail(host, user: nil, port: nil)))
        }
        return found
    }

    /// The hosts of `~/.ssh/config` signed in to with a password, which ssh's config can't say; the password is in
    /// the keychain under the login's account.
    nonisolated static let passwordHostsKey = "ServerPasswordHosts"

    /// How a Host of `~/.ssh/config` is signed in to: nil for ssh's own way (its config, keys and agent).
    static func login(of host: String) -> SSHLogin? {
        (UserDefaults.standard.stringArray(forKey: passwordHostsKey) ?? []).contains(host) ? SSHLogin(method: .password) : nil
    }

    static func setUsesPassword(_ uses: Bool, host: String) {
        var hosts = Set(UserDefaults.standard.stringArray(forKey: passwordHostsKey) ?? [])
        if uses { hosts.insert(host) } else { hosts.remove(host) }
        UserDefaults.standard.set(hosts.sorted(), forKey: passwordHostsKey)
    }

    /// Drops what was opened of `name`, so it is reached again as it is set now.
    func forget(_ name: String) { browsers[name]?.modelSession.stop(); browsers[name] = nil }

    /// Closes what was opened of `name` — its browser, and ssh's shared connection to it — and leaves it unpicked,
    /// so it connects again only when picked.
    func disconnect(_ name: String) {
        let host = browsers[name]?.host as? SSHHost
        forget(name)
        if selection == name { selection = nil }
        if let host { Task { await host.disconnect() } }
    }

    /// Whether AI Studio has reached this server since the page opened.
    func isOpen(_ name: String) -> Bool { browsers[name]?.home != nil }

    func browser(_ entry: ServerEntry) -> ServerBrowser {
        if let browser = browsers[entry.name], browser.entry == entry { return browser }
        browsers[entry.name]?.modelSession.stop()
        let browser = ServerBrowser(entry)
        browsers[entry.name] = browser
        return browser
    }
}

/// One server: its folders, the picked file's text, and its processes.
@MainActor
@Observable
final class ServerBrowser {
    enum Tab: String { case files, processes, models }
    let modelSession = ServerModelSession()
    static let thisMac = "This Mac"
    /// A server's name as shown: this Mac's in the user's language, a host's as it is.
    static func title(_ name: String) -> String { name == thisMac ? String(localized: "This Mac") : name }

    let entry: ServerEntry
    let host: any ProjectHost
    var tab = Tab.files
    private(set) var home: String?
    private(set) var path = ""
    var typedPath = ""
    private(set) var entries: [RemoteEntry] = []
    private(set) var error: String?
    private(set) var isLoading = false
    var picked = Set<RemoteEntry.ID>()
    /// Names starting with a dot, hidden as Finder hides them.
    var showsHidden = false { didSet { updateFiles() } }
    var fileOrder = [KeyPathComparator(\RemoteEntry.name)] { didSet { updateFiles() } }
    private(set) var shownEntries: [RemoteEntry] = []
    private var fileRequest = 0
    private var previewRequest = 0
    private func updateFiles() {
        shownEntries = (showsHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }).sorted(using: fileOrder)
    }

    func closePreview() {
        previewRequest += 1
        preview = nil
        picked = []
    }
    private(set) var preview: (name: String, text: String)?
    private var processes: [RemoteProcess] = []
    private(set) var shownProcesses: [RemoteProcess] = []
    var processOrder = [KeyPathComparator(\RemoteProcess.cpu, order: .reverse)] {
        didSet { updateProcesses() }
    }
    var processSearch = "" { didSet { updateProcesses(debounce: true) } }
    private var processRefresh: ContinuousClock.Instant?
    private var processRequest = 0
    @ObservationIgnored private var filtering: Task<Void, Never>?
    private(set) var processError: String?
    /// What a write said when it failed.
    var problem: String?

    init(_ entry: ServerEntry) {
        self.entry = entry
        host = entry.name == Self.thisMac ? LocalHost() : SSHHost(host: entry.name, login: entry.login, vault: KeychainVault())
    }

    /// Tries again after it couldn't reach the server.
    func retry() async {
        error = nil
        await start()
    }

    func start() async {
        guard home == nil, !isLoading else { return }
        isLoading = true
        do {
            let home = try await host.home()
            self.home = home
            await open(home)
        } catch {
            self.error = error.localizedDescription
            isLoading = false
        }
    }

    func open(_ folder: String) async {
        fileRequest += 1
        let request = fileRequest
        previewRequest += 1
        isLoading = true
        defer { if request == fileRequest { isLoading = false } }
        do {
            let listing = try await host.entries(in: folder)
            guard request == fileRequest else { return }
            entries = listing
            updateFiles()
            path = folder
            typedPath = folder
            closePreview()
            error = nil
        } catch {
            guard request == fileRequest else { return }
            self.error = error.localizedDescription
        }
    }

    func reload() async { await open(path) }

    func up() async {
        let parent = (path as NSString).deletingLastPathComponent
        await open(parent.isEmpty ? "/" : parent)
    }

    func full(_ name: String) -> String { RemoteListing.join(path, name) }

    /// A folder opens; a file shows its text when it's small and text.
    func activate(_ entry: RemoteEntry) async {
        previewRequest += 1
        let request = previewRequest
        if entry.isFolder {
            await open(full(entry.name))
            return
        }
        guard entry.size <= 2_000_000 else {
            preview = (entry.name, String(localized: "Too big to show here: download it."))
            return
        }
        do {
            let text = try await Self.readPreview(host, path: full(entry.name))
            guard request == previewRequest else { return }
            preview = (entry.name, text)
        } catch {
            guard request == previewRequest else { return }
            problem = error.localizedDescription
        }
    }

    @concurrent private static func readPreview(_ host: any ProjectHost, path: String) async throws -> String {
        let data = try await host.read(path)
        return String(data: data, encoding: .utf8) ?? String(localized: "Not text: download it.")
    }

    func makeFolder(_ name: String) async {
        await change { try await $0.host.makeFolder($0.full(name)) }
    }

    func rename(_ entry: RemoteEntry, to name: String) async {
        await change { try await $0.host.move($0.full(entry.name), to: $0.full(name)) }
    }

    func delete(_ names: [String]) async {
        guard let home else { return }
        await change { browser in
            for name in names { try await browser.host.remove(browser.full(name), home: home) }
        }
    }

    func upload(_ files: [URL]) async {
        await change { browser in
            for file in files {
                let data = try Data(contentsOf: file)
                try await browser.host.write(data, to: browser.full(file.lastPathComponent))
            }
        }
    }

    func download(_ entry: RemoteEntry, to destination: URL) async {
        do {
            try await host.read(full(entry.name)).write(to: destination)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func change(_ work: (ServerBrowser) async throws -> Void) async {
        do {
            try await work(self)
        } catch {
            problem = error.localizedDescription
        }
        await reload()
    }

    private func updateProcesses(debounce: Bool = false) {
        filtering?.cancel()
        filtering = Task { [weak self, processes, processOrder, processSearch] in
            if debounce { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            let rows = await RemoteProcess.rows(processes, search: processSearch, order: processOrder)
            guard !Task.isCancelled else { return }
            self?.shownProcesses = rows
        }
    }

    func pollProcesses() async {
        while !Task.isCancelled {
            if let processRefresh {
                try? await Task.sleep(until: processRefresh.advanced(by: .seconds(5)), clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            await loadProcesses()
        }
    }

    private func loadProcesses() async {
        processRequest += 1
        let request = processRequest
        do {
            let rows = try await host.processes()
            guard request == processRequest, !Task.isCancelled else { return }
            processes = rows
            updateProcesses()
            processError = nil
        } catch {
            guard request == processRequest, !Task.isCancelled else { return }
            processError = error.localizedDescription
        }
        processRefresh = .now
    }

    func signal(_ pid: Int, kill: Bool) async {
        do {
            try await host.signal(pid, kill: kill)
        } catch {
            problem = error.localizedDescription
        }
        await loadProcesses()
    }
}

// MARK: Page

/// Servers: the SSH hosts of `~/.ssh/config` and of the projects; a picked one's files — browse, read, upload,
/// download, new folder, rename, delete — and its processes, which can be stopped. Nothing connects until a server
/// is picked; every change asks first.
struct ServersPage: View {
    let projects: ProjectList
    @State private var model = ServersModel()
    @State private var adding = false
    /// The hosts' list, shown and hidden as every page's panel (⌥⌘0).
    @AppStorage("ShowsServersPanel") private var showsHosts = true
    /// The Host of `~/.ssh/config` being edited.
    @State private var editing: SSHConfigFile.Host?
    @State private var removing: ServerEntry?
    @State private var configProblem: String?
    /// Bumped when `~/.ssh/config` changes here, so the list reads it again.
    @State private var configVersion = 0

    private func row(_ server: ServerEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(verbatim: ServerBrowser.title(server.name)).lineLimit(1)
                    if model.isOpen(server.name) {
                        Circle().fill(StudioColor.success).frame(width: 6, height: 6).help("Connected")
                    }
                }
                if let line = [server.project, server.detail].compactMap({ $0 }).joined(separator: " · ").nilIfEmpty {
                    Text(verbatim: line).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        } icon: {
            Image(systemName: server.name == ServerBrowser.thisMac ? "laptopcomputer" : "server.rack")
        }
        .tag(server.name)
        .contextMenu {
            if canEdit(server) {
                Button("Edit…") { edit(server) }
            }
            if model.isOpen(server.name), server.name != ServerBrowser.thisMac {
                Button("Disconnect") { model.disconnect(server.name) }
            }
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(server.detail ?? server.name, forType: .string)
            }
        }
    }

    /// A Host of `~/.ssh/config` with a block of its own: a project's server is edited in its project, This Mac not at all.
    private func canEdit(_ server: ServerEntry) -> Bool {
        server.project == nil && server.name != ServerBrowser.thisMac && model.hasBlock(server.name)
    }

    private func hostBlock(_ name: String) -> SSHConfigFile.Host? {
        (try? String(contentsOf: SSHConfigFile.url, encoding: .utf8)).flatMap { SSHConfigFile.host(named: name, in: $0) }
    }

    private func edit(_ server: ServerEntry) {
        editing = hostBlock(server.name)
    }

    /// Writes the host into `~/.ssh/config` — a new block, or `original`'s changed — and how it is signed in to.
    private func save(_ host: SSHConfigFile.Host, replacing original: String?, password: ServerSheet.Password) {
        do {
            let vault = KeychainVault()
            let login = SSHLogin(method: .password)
            let account = login.passwordAccount(host: host.name)
            let old = original.flatMap { $0 == host.name ? nil : login.passwordAccount(host: $0) }
            let next: String?
            switch password {
            case .none: next = nil
            case .keep:
                guard let value = try vault.read(old ?? account) else { throw CocoaError(.fileReadNoSuchFile) }
                next = value
            case .new(let value): next = value
            }
            try vault.replacing(account, with: next) {
                try SSHConfigFile.change { text in
                    if let original { return SSHConfigFile.editing(original, to: host, in: text) }
                    return SSHConfigFile.adding(host, to: text)
                }
            }
            ServersModel.setUsesPassword(next != nil, host: host.name)
            if let original, let old {
                ServersModel.setUsesPassword(false, host: original)
                model.forget(original)
                do { try vault.delete(old) } catch { configProblem = error.localizedDescription }
            }
            model.forget(host.name)
            configVersion += 1
            model.selection = host.name
        } catch {
            configProblem = error.localizedDescription
        }
    }

    var body: some View {
        let servers = model.servers(projects: projects.projects)
        let chosen = servers.first { $0.name == model.selection }
        // As the project pages: the servers where Code has the file tree, what's on the chosen one in the middle.
        SectionPage(title: "Servers", subtitle: "This Mac and your SSH hosts: their files and processes") {
            ProjectNavigatorSplit(shown: $showsHosts) {
                Group {
                    if let name = model.selection, let server = servers.first(where: { $0.name == name }) {
                        ServerView(browser: model.browser(server), address: server.detail ?? server.name,
                                   edit: canEdit(server) ? { edit(server) } : nil) { model.disconnect(server.name) }
                            .id(name)
                    } else {
                        ConnectionOverview(title: "Choose a Server",
                                           hint: "Its files and processes open here. AI Studio connects only to the server you choose, with ssh and your keys.") {
                            ForEach(servers) { server in
                                ConnectionChoice(name: ServerBrowser.title(server.name),
                                                 icon: server.name == ServerBrowser.thisMac ? "laptopcomputer" : "server.rack",
                                                 detail: [server.project, server.detail].compactMap { $0 }.joined(separator: " · ")) {
                                    model.selection = server.name
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } navigator: {
                VStack(spacing: 0) {
                    NavigatorPanel(title: "Servers (\(servers.count))", symbol: "server.rack", dense: false) {
                        List(selection: $model.selection) {
                            // This Mac first, on its own: it is neither a project's host nor one of ~/.ssh/config.
                            let thisMac = servers.filter { $0.name == ServerBrowser.thisMac }
                            // Each group in the order the user dragged its servers into.
                            let order = NavigatorOrder.shared
                            let fromProjects = order.sorted(servers.filter { $0.project != nil }, "servers", name: \.name)
                            let fromConfig = order.sorted(servers.filter { $0.project == nil && $0.name != ServerBrowser.thisMac }, "servers", name: \.name)
                            if !thisMac.isEmpty {
                                Section { ForEach(thisMac) { row($0) } }
                            }
                            if !fromProjects.isEmpty {
                                Section("Projects") {
                                    // The list's own reordering: SwiftUI's drag in its rows hung the app (2026-12-16).
                                    ForEach(fromProjects) { row($0) }
                                        .onMove { order.move(fromOffsets: $0, toOffset: $1, among: fromProjects.map(\.name), "servers") }
                                }
                            }
                            if !fromConfig.isEmpty {
                                Section("SSH config") {
                                    // The list's own reordering: SwiftUI's drag in its rows hung the app (2026-12-16).
                                    ForEach(fromConfig) { row($0) }
                                        .onMove { order.move(fromOffsets: $0, toOffset: $1, among: fromConfig.map(\.name), "servers") }
                                }
                            }
                        }
                        .overlay {
                            if servers.isEmpty {
                                note("No servers yet: hosts of ~/.ssh/config and projects on SSH hosts show here.")
                                    .multilineTextAlignment(.center)
                                    .padding()
                            }
                        }
                    }
                    // As a Mac list's foot: add and remove, then the file itself.
                    ListFoot(remove: chosen == nil || chosen?.project != nil || chosen?.name == ServerBrowser.thisMac ? nil : { removing = chosen },
                             removeHelp: chosen?.project != nil ? "A project's server goes with its project" : "Remove the server from ~/.ssh/config") {
                        ListFootAdd.button("Add a server to ~/.ssh/config") { adding = true }
                    } trailing: {
                        Button {
                            if let chosen { edit(chosen) }
                        } label: {
                            Image(systemName: "pencil").frame(width: 22, height: 20)
                        }
                        .buttonStyle(.borderless)
                        .disabled(chosen.map(canEdit) != true)
                        .help(chosen?.project != nil ? "A project's server is changed in Edit Project → Where It Runs" : "Edit the server: address, user, port, key or password")
                        .accessibilityLabel("Edit Server")
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(SSHConfigFile.url)
                        } label: {
                            Image(systemName: "doc.text").frame(width: 22, height: 20)
                        }
                        .buttonStyle(.borderless)
                        .help("Open ~/.ssh/config")
                        .accessibilityLabel("Edit SSH Config")
                    }
                }
            }
        } accessory: {
            PanelToggle(side: .navigator, shown: $showsHosts, help: "Show or hide the hosts (⌥⌘0)")
        }
        .navigationTitle("Servers")
        .sheet(isPresented: $adding) {
            ServerSheet(original: nil, usesPassword: false) { host, password in save(host, replacing: nil, password: password) }
        }
        .sheet(item: Binding(get: { editing.map(EditedHost.init) }, set: { editing = $0?.host })) { edited in
            ServerSheet(original: edited.host, usesPassword: ServersModel.login(of: edited.host.name) != nil) { host, password in
                save(host, replacing: edited.host.name, password: password)
            }
        }
        .confirmationDialog("Remove “\(removing?.name ?? "")” from ~/.ssh/config?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                guard let name = removing?.name else { return }
                do {
                    try SSHConfigFile.change { SSHConfigFile.removing(name, from: $0) }
                    try? KeychainVault().delete(SSHLogin(method: .password).passwordAccount(host: name))
                    ServersModel.setUsesPassword(false, host: name)
                    model.forget(name)
                    if model.selection == name { model.selection = nil }
                    configVersion += 1
                } catch {
                    configProblem = error.localizedDescription
                }
                removing = nil
            }
        } message: {
            Text("Its Host block goes; the file as it was is kept beside it as config.ai-studio-backup.")
        }
        .alert("~/.ssh/config can't be changed", isPresented: Binding(get: { configProblem != nil }, set: { if !$0 { configProblem = nil } })) {
            Button("OK") { configProblem = nil }
        } message: {
            Text(verbatim: configProblem ?? "")
        }
        .task(id: configVersion) { await model.refreshConfig() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            configVersion += 1
        }
        .onAppear {
            #if DEBUG
            // `-StudioServer local` picks This Mac, `-StudioServer name` that server.
            if let server = UserDefaults.standard.string(forKey: "StudioServer") { model.selection = server == "local" ? ServerBrowser.thisMac : server }
            // `-StudioServerEdit YES` in a demo copy opens the edit sheet on a made-up host, for screenshots.
            if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.bool(forKey: "StudioServerEdit") {
                model.selection = "staging"
                editing = SSHConfigFile.Host(name: "staging", address: "staging.invalid", user: "deploy", port: 22)
            }
            #endif
        }
    }
}

private struct ServerView: View {
    @Bindable var browser: ServerBrowser
    let address: String
    /// Its `~/.ssh/config` block edited; nil for a project's server.
    let edit: (() -> Void)?
    let disconnect: () -> Void

    var body: some View {
        // The server's name in the title, Files | Processes in the toolbar, as a Mac window has them.
        Group {
            switch browser.tab {
            case .files: ServerFilesView(browser: browser)
            case .processes: ServerProcessesView(browser: browser)
            case .models:
                if let host = browser.host as? SSHHost { ServerModels(host: host, session: browser.modelSession) }
            }
        }
        .navigationTitle(ServerBrowser.title(browser.entry.name))
        .navigationSubtitle(browser.entry.detail ?? "")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $browser.tab) {
                    Label("Files", systemImage: "folder").tag(ServerBrowser.Tab.files)
                    Label("Processes", systemImage: "cpu").tag(ServerBrowser.Tab.processes)
                    if browser.host is SSHHost { Label("Models", systemImage: "cpu").tag(ServerBrowser.Tab.models) }
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleOnly)
                .fixedSize()
            }
            if browser.entry.name != ServerBrowser.thisMac {
                // The host's actions in one menu, as its row's: an eject button of its own stood alone in the corner.
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if let edit { Button("Edit…", action: edit) }
                        Button("Copy Address") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(address, forType: .string)
                        }
                        Divider()
                        Button("Disconnect", action: disconnect)
                            .disabled(browser.home == nil && browser.error == nil)
                            .help("Its shared ssh connection closes once nothing runs over it")
                    } label: {
                        Label("Server", systemImage: "ellipsis.circle")
                    }
                    .menuIndicator(.hidden)
                    .help("Edit, copy the address or disconnect \(browser.entry.name)")
                }
            }
        }
        .task { await browser.start() }
        .alert("It didn't work", isPresented: Binding(get: { browser.problem != nil }, set: { if !$0 { browser.problem = nil } })) {
            Button("OK") { browser.problem = nil }
        } message: {
            Text(verbatim: browser.problem ?? "")
        }
    }
}

// MARK: Files

private struct ServerFilesView: View {
    @Bindable var browser: ServerBrowser
    @State private var asksToDelete = false
    @State private var newFolder: String?
    @State private var renaming: RemoteEntry?
    @State private var newName = ""

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = browser.error {
                ContentUnavailableView {
                    Label("Can’t Reach \(browser.entry.name)", systemImage: "network.slash")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Try Again") { Task { await browser.retry() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RememberedSplit(storageKey: "ServerPreviewShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: browser.preview == nil) {
                    table
                        .overlay {
                            if browser.entries.isEmpty {
                                if browser.home == nil {
                                    ProgressView("Connecting to \(browser.entry.name)…")
                                } else if !browser.isLoading {
                                    Text("Empty folder").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let preview = browser.preview {
                        VStack(spacing: 0) {
                            HStack {
                                Text(verbatim: preview.name).font(.headline).lineLimit(1)
                                Spacer()
                                Button {
                                    browser.closePreview()
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.borderless)
                                .help("Close")
                                .accessibilityLabel("Close")
                            }
                            .padding(8)
                            ScrollView([.vertical, .horizontal]) {
                                Text(verbatim: preview.text)
                                    .font(.code(-1))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .confirmationDialog(deleteTitle, isPresented: $asksToDelete) {
            Button("Delete", role: .destructive) {
                let names = Array(browser.picked)
                Task { await browser.delete(names) }
            }
        } message: {
            Text("Folders go with everything in them. There's no undo on the server.")
        }
        .alert("New Folder", isPresented: Binding(get: { newFolder != nil }, set: { if !$0 { newFolder = nil } })) {
            TextField("Name", text: Binding(get: { newFolder ?? "" }, set: { newFolder = $0 }))
            Button("Create") {
                if let name = newFolder, !name.isEmpty { Task { await browser.makeFolder(name) } }
                newFolder = nil
            }
            Button("Cancel", role: .cancel) { newFolder = nil }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let entry = renaming, !newName.isEmpty, newName != entry.name { Task { await browser.rename(entry, to: newName) } }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private var deleteTitle: String {
        browser.picked.count == 1 ? String(localized: "Delete “\(browser.picked.first!)”?") : String(localized: "Delete \(browser.picked.count) items?")
    }

    private var pickedEntries: [RemoteEntry] {
        guard !browser.picked.isEmpty else { return [] }
        return browser.entries.filter { browser.picked.contains($0.id) }
    }

    /// As Finder's toolbar: where to go, the path, then what to do — each kind in a group of its own.
    private var pathBar: some View {
        HStack(spacing: 8) {
            ControlGroup {
                Button { Task { await browser.up() } } label: { Label("Up a folder", systemImage: "chevron.up") }
                    .help("Up a folder")
                    .disabled(browser.path == "/" || browser.path.isEmpty)
                Button { if let home = browser.home { Task { await browser.open(home) } } } label: { Label("Home folder", systemImage: "house") }
                    .help("Home folder")
                    .disabled(browser.home == nil)
            }
            .fixedSize()
            TextField("Path", text: $browser.typedPath, prompt: Text(verbatim: "/"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { Task { await browser.open(browser.typedPath) } }
            if browser.isLoading { ProgressView().controlSize(.small) }
            ControlGroup {
                Button { Task { await browser.reload() } } label: { Label("Read again", systemImage: "arrow.clockwise") }
                    .help("Read again")
                Toggle(isOn: $browser.showsHidden) { Label("Show hidden files", systemImage: browser.showsHidden ? "eye.fill" : "eye") }
                    .help("Show hidden files")
            }
            .fixedSize()
            ControlGroup {
                Button { newFolder = "" } label: { Label("New Folder…", systemImage: "folder.badge.plus") }
                    .help("New Folder…")
                Button(action: upload) { Label("Upload Files…", systemImage: "square.and.arrow.up") }
                    .help("Upload Files…")
                Button(action: download) { Label("Download…", systemImage: "square.and.arrow.down") }
                    .help("Download…")
                    .disabled(browser.picked.count != 1 || pickedEntries.first?.isFolder != false)
                Button { asksToDelete = true } label: { Label("Delete…", systemImage: "trash") }
                    .help("Delete…")
                    .disabled(browser.picked.isEmpty)
            }
            .fixedSize()
        }
        .labelStyle(.iconOnly)
        .disabled(browser.home == nil)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var table: some View {
        Table(browser.shownEntries, selection: $browser.picked, sortOrder: $browser.fileOrder) {
            TableColumn("Name", value: \.name) { entry in
                Label {
                    Text(verbatim: entry.name)
                } icon: {
                    Image(systemName: entry.isFolder ? (entry.isLink ? "folder.badge.questionmark" : "folder.fill") : (entry.isLink ? "link" : "doc"))
                        .foregroundStyle(entry.isFolder ? StudioColor.accent : .secondary)
                }
            }
            .width(min: 160, ideal: 280)
            TableColumn("Size", value: \.size) { entry in
                Text(verbatim: entry.isFolder ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Modified") { entry in
                Text(verbatim: entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "")
                    .foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 150)
            TableColumn("Permissions", value: \.permissions) { entry in
                Text(verbatim: entry.permissions).font(.code(-1)).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 100)
            TableColumn("Owner", value: \.owner) { entry in
                Text(verbatim: entry.owner).foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 80)
        }
        .contextMenu(forSelectionType: RemoteEntry.ID.self) { names in
            if names.count == 1, let entry = browser.entries.first(where: { names.contains($0.id) }) {
                Button(entry.isFolder ? "Open" : "Show") { Task { await browser.activate(entry) } }
                Button("Rename…") {
                    newName = entry.name
                    renaming = entry
                }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(browser.full(entry.name), forType: .string)
                }
            }
            if !names.isEmpty {
                Divider()
                Button("Delete…", role: .destructive) {
                    browser.picked = names
                    asksToDelete = true
                }
            }
        } primaryAction: { names in
            if let entry = browser.entries.first(where: { names.contains($0.id) }) { Task { await browser.activate(entry) } }
        }
    }

    private func upload() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = String(localized: "Files to upload to \(browser.path)")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let taken = urls.map(\.lastPathComponent).filter { name in browser.entries.contains { $0.name == name } }
        if !taken.isEmpty {
            let alert = NSAlert()
            alert.messageText = String(localized: "Replace \(taken.joined(separator: ", ")) on the server?")
            alert.addButton(withTitle: String(localized: "Replace"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await browser.upload(urls) }
    }

    private func download() {
        guard let entry = pickedEntries.first else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await browser.download(entry, to: url) }
    }
}

// MARK: Processes

private struct ServerProcessesView: View {
    @Bindable var browser: ServerBrowser
    @State private var picked: RemoteProcess.ID?
    @State private var stopping: (process: RemoteProcess, kill: Bool)?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $browser.processSearch, prompt: Text("PID, user or command"))
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(maxWidth: 280)
                Text("\(browser.shownProcesses.count) processes").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                ControlGroup {
                    Button("Stop…") { if let process { stopping = (process, false) } }
                        .help("Ask the process to stop (TERM)")
                    Button("Force Stop…") { if let process { stopping = (process, true) } }
                        .help("Stop the process at once (KILL)")
                }
                .fixedSize()
                .disabled(process == nil)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = browser.processError {
                SQLProblem(text: error)
            } else {
                Table(browser.shownProcesses, selection: $picked, sortOrder: $browser.processOrder) {
                    TableColumn("PID", value: \.pid) { Text(verbatim: "\($0.pid)").monospacedDigit() }.width(min: 50, ideal: 60)
                    TableColumn("User", value: \.user) { Text(verbatim: $0.user) }.width(min: 50, ideal: 80)
                    TableColumn("CPU %", value: \.cpu) { Text(verbatim: String(format: "%.1f", $0.cpu)).monospacedDigit() }.width(min: 44, ideal: 54)
                    TableColumn("Memory %", value: \.memory) { Text(verbatim: String(format: "%.1f", $0.memory)).monospacedDigit() }.width(min: 50, ideal: 64)
                    TableColumn("Resident", value: \.resident) {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64($0.resident) * 1024, countStyle: .memory)).monospacedDigit()
                    }
                    .width(min: 60, ideal: 76)
                    TableColumn("Time", value: \.elapsed) { Text(verbatim: $0.elapsed).monospacedDigit() }.width(min: 60, ideal: 80)
                    TableColumn("Command", value: \.command) {
                        Text(verbatim: $0.command).font(.code(-1)).lineLimit(1).help(Text(verbatim: $0.command))
                    }
                }
            }
        }
        .task { await browser.pollProcesses() }
        .confirmationDialog(stopTitle, isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })) {
            Button(stopping?.kill == true ? "Force Stop" : "Stop", role: .destructive) {
                if let stopping { Task { await browser.signal(stopping.process.pid, kill: stopping.kill) } }
                stopping = nil
            }
        } message: {
            Text(verbatim: stopping?.process.command ?? "")
        }
    }

    private var process: RemoteProcess? { browser.shownProcesses.first { $0.pid == picked } }

    private var stopTitle: String {
        guard let stopping else { return "" }
        return String(localized: "Stop process \(stopping.process.pid) on \(browser.entry.name)?")
    }

}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A server for `~/.ssh/config`: its name in AI Studio and in `ssh <name>`, where it is, who logs in and with which key.
private struct EditedHost: Identifiable {
    let host: SSHConfigFile.Host
    var id: String { host.name }
}

/// Adds a server to `~/.ssh/config` or changes one there, and how it is signed in to: ssh's own way — keys, the SSH
/// agent — or a password, kept in the keychain.
struct ServerSheet: View {
    enum Password { case none, keep, new(String) }
    enum Method: Hashable { case key, password }

    let original: SSHConfigFile.Host?
    let save: (SSHConfigFile.Host, Password) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host: SSHConfigFile.Host
    @State private var port: String
    @State private var method: Method
    @State private var password = ""
    private let hadPassword: Bool

    init(original: SSHConfigFile.Host?, usesPassword: Bool, save: @escaping (SSHConfigFile.Host, Password) -> Void) {
        self.original = original
        self.save = save
        _host = State(initialValue: original ?? SSHConfigFile.Host(name: "", address: ""))
        _port = State(initialValue: original?.port.map(String.init) ?? "")
        _method = State(initialValue: usesPassword ? .password : .key)
        hadPassword = usesPassword && original.map {
            (try? KeychainVault().read(SSHLogin(method: .password).passwordAccount(host: $0.name))) ?? nil
        } != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(original == nil ? "Add a Server" : "Edit the Server")
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Name", text: $host.name, prompt: Text(verbatim: "staging"))
                    TextField("Address", text: $host.address, prompt: Text(verbatim: "10.0.0.5"))
                    TextField("User", text: $host.user, prompt: Text(verbatim: "root"))
                    TextField("Port", text: $port, prompt: Text(verbatim: "22"))
                }
                Section {
                    Picker("Sign In With", selection: $method) {
                        Text("Key").tag(Method.key)
                        Text("Password").tag(Method.password)
                    }
                    .pickerStyle(.segmented)
                    switch method {
                    case .key:
                        HStack {
                            TextField("Key", text: $host.identityFile, prompt: Text("From the SSH agent"))
                            Button("Choose…") { chooseKey() }
                        }
                    case .password:
                        SecureField("Password", text: $password, prompt: hadPassword ? Text("Saved in the Keychain") : Text("Required"))
                    }
                } footer: {
                    Text(method == .key
                         ? "ssh signs in with this key, or with the keys of the SSH agent and ~/.ssh/config."
                         : "The password is kept in AI Studio's keychain, never in ~/.ssh/config; ssh asks for it only through AI Studio.")
                }
            }
            .formStyle(.grouped)
            if let problem, !host.name.isEmpty {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(StudioColor.failure)
                    .padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add" : "Save") {
                    save(shown, passwordChange)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
            .padding(20)
        }
        .frame(width: 460)
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL.homeDirectory.appending(path: ".ssh")
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            let path = url.path(percentEncoded: false)
            let home = URL.homeDirectory.path(percentEncoded: false)
            host.identityFile = path.hasPrefix(home) ? "~/" + path.dropFirst(home.count).drop { $0 == "/" } : path
        }
    }

    private var passwordChange: Password {
        switch method {
        case .key: .none
        case .password: password.isEmpty ? .keep : .new(password)
        }
    }

    private var problem: String? {
        if let problem = shown.problem { return problem }
        if method == .password, password.isEmpty, !hadPassword { return String(localized: "Type the password.") }
        return nil
    }

    /// The host as typed: the address the name when none is given; a password sign-in names no key.
    private var shown: SSHConfigFile.Host {
        var shown = host
        shown.port = Int(port.trimmingCharacters(in: .whitespaces))
        if shown.address.trimmingCharacters(in: .whitespaces).isEmpty { shown.address = shown.name }
        if method == .password { shown.identityFile = "" }
        return shown
    }
}
