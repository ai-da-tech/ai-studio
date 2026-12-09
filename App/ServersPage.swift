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

    func servers(projects: [Project]) -> [ServerEntry] {
        var found: [ServerEntry] = []
        #if DEBUG
        // A demo copy never lists, and so never reaches, the user's own hosts: made-up ones in their place.
        if UserDefaults.standard.bool(forKey: "StudioDemo") {
            found = [ServerEntry(name: "staging", login: nil, project: nil, detail: "deploy@staging.invalid:22"),
                     ServerEntry(name: "build-box", login: nil, project: nil, detail: "ci@build-box.invalid")]
            if UserDefaults.standard.string(forKey: "StudioServer") == "local" {
                found.insert(ServerEntry(name: ServerBrowser.thisMac, login: nil, project: nil), at: 0)
            }
            return found
        }
        #endif
        let config = ProjectSetupCatalog.sshHostDetails()
        func detail(_ host: String, user: String?, port: Int?) -> String? {
            let known = config[host]
            let address = known?.address ?? host
            let user = user ?? known?.user
            let port = port ?? known?.port
            let text = (user.map { "\($0)@" } ?? "") + address + (port.map { ":\($0)" } ?? "")
            return text == host ? nil : text
        }
        for project in projects {
            if case .ssh(let host, let login) = project.environment, !found.contains(where: { $0.name == host }) {
                found.append(ServerEntry(name: host, login: login, project: project.name, detail: detail(host, user: login?.user, port: login?.port)))
            }
        }
        for host in ProjectSetupCatalog.sshHosts() where !found.contains(where: { $0.name == host }) {
            found.append(ServerEntry(name: host, login: nil, project: nil, detail: detail(host, user: nil, port: nil)))
        }
        #if DEBUG
        // `-StudioServer local` lists this Mac too, for screenshots without reaching any server.
        if UserDefaults.standard.string(forKey: "StudioServer") == "local" {
            found.insert(ServerEntry(name: ServerBrowser.thisMac, login: nil, project: nil), at: 0)
        }
        #endif
        return found
    }

    /// Whether AI Studio has reached this server since the page opened.
    func isOpen(_ name: String) -> Bool { browsers[name]?.home != nil }

    func browser(_ entry: ServerEntry) -> ServerBrowser {
        if let browser = browsers[entry.name], browser.entry == entry { return browser }
        let browser = ServerBrowser(entry)
        browsers[entry.name] = browser
        return browser
    }
}

/// One server: its folders, the picked file's text, and its processes.
@MainActor
@Observable
final class ServerBrowser {
    enum Tab: String { case files, processes }
    static let thisMac = "This Mac"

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
    var showsHidden = false
    var shownEntries: [RemoteEntry] { showsHidden ? entries : entries.filter { !$0.name.hasPrefix(".") } }
    private(set) var preview: (name: String, text: String)?
    private(set) var processes: [RemoteProcess] = []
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
        guard home == nil else { return }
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
        isLoading = true
        defer { isLoading = false }
        do {
            entries = try await host.entries(in: folder)
            path = folder
            typedPath = folder
            picked = []
            preview = nil
            error = nil
        } catch {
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
        if entry.isFolder {
            await open(full(entry.name))
            return
        }
        guard entry.size <= 2_000_000 else {
            preview = (entry.name, String(localized: "Too big to show here: download it."))
            return
        }
        do {
            let data = try await host.read(full(entry.name))
            preview = (entry.name, String(data: data, encoding: .utf8) ?? String(localized: "Not text: download it."))
        } catch {
            problem = error.localizedDescription
        }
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

    func loadProcesses() async {
        do {
            processes = try await host.processes().sorted { $0.cpu > $1.cpu }
            processError = nil
        } catch {
            processError = error.localizedDescription
        }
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
    @State private var removing: ServerEntry?
    @State private var configProblem: String?
    /// Bumped when `~/.ssh/config` changes here, so the list reads it again.
    @State private var configVersion = 0

    private func row(_ server: ServerEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(verbatim: server.name).lineLimit(1)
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
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(server.detail ?? server.name, forType: .string)
            }
        }
    }

    var body: some View {
        let _ = configVersion
        let servers = model.servers(projects: projects.projects)
        let chosen = servers.first { $0.name == model.selection }
        // As the project pages: the servers where Code has the file tree, what's on the chosen one in the middle.
        SectionPage(title: "Servers", subtitle: "This Mac and your SSH hosts: their files and processes") {
            ProjectNavigatorSplit(alwaysShown: true) {
                Group {
                    if let name = model.selection, let server = servers.first(where: { $0.name == name }) {
                        ServerView(browser: model.browser(server))
                            .id(name)
                    } else {
                        ContentUnavailableView {
                            Label("Choose a Server", systemImage: "server.rack")
                        } description: {
                            Text("Its files and processes open here. AI Studio connects only to the server you choose, with ssh and your keys.")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } navigator: {
                VStack(spacing: 0) {
                    NavigatorPanel(title: "Hosts (\(servers.count))", symbol: "server.rack") {
                        List(selection: $model.selection) {
                            // This Mac first, on its own: it is neither a project's host nor one of ~/.ssh/config.
                            let thisMac = servers.filter { $0.name == ServerBrowser.thisMac }
                            let fromProjects = servers.filter { $0.project != nil }
                            let fromConfig = servers.filter { $0.project == nil && $0.name != ServerBrowser.thisMac }
                            if !thisMac.isEmpty {
                                Section { ForEach(thisMac) { row($0) } }
                            }
                            if !fromProjects.isEmpty {
                                Section("Projects") { ForEach(fromProjects) { row($0) } }
                            }
                            if !fromConfig.isEmpty {
                                Section("SSH config") { ForEach(fromConfig) { row($0) } }
                            }
                        }
                        .environment(\.sidebarRowSize, .small)
                        .overlay {
                            if servers.isEmpty {
                                note("No servers yet: hosts of ~/.ssh/config and projects on SSH hosts show here.")
                                    .multilineTextAlignment(.center)
                                    .padding()
                            }
                        }
                    }
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    // As a Mac list's foot: add and remove, then the file itself.
                    HStack(spacing: 2) {
                        Button { adding = true } label: { Image(systemName: "plus").frame(width: 22, height: 20) }
                            .help("Add a server to ~/.ssh/config")
                            .accessibilityLabel("Add Server")
                        Button { removing = chosen } label: { Image(systemName: "minus").frame(width: 22, height: 20) }
                            .disabled(chosen == nil || chosen?.project != nil || chosen?.name == ServerBrowser.thisMac)
                            .help(chosen?.project != nil ? "A project's server goes with its project" : "Remove the server from ~/.ssh/config")
                            .accessibilityLabel("Remove Server")
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(SSHConfigFile.url)
                        } label: {
                            Image(systemName: "square.and.pencil").frame(width: 22, height: 20)
                        }
                        .help("Open ~/.ssh/config")
                        .accessibilityLabel("Edit SSH Config")
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary.opacity(0.15))
                }
            }
        }
        .navigationTitle("Servers")
        .sheet(isPresented: $adding) {
            AddServerSheet { host in
                do {
                    try SSHConfigFile.change { SSHConfigFile.adding(host, to: $0) }
                    configVersion += 1
                    model.selection = host.name
                } catch {
                    configProblem = error.localizedDescription
                }
            }
        }
        .confirmationDialog("Remove “\(removing?.name ?? "")” from ~/.ssh/config?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                guard let name = removing?.name else { return }
                do {
                    try SSHConfigFile.change { SSHConfigFile.removing(name, from: $0) }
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
        .onAppear {
            #if DEBUG
            if UserDefaults.standard.string(forKey: "StudioServer") == "local" { model.selection = ServerBrowser.thisMac }
            #endif
        }
    }
}

private struct ServerView: View {
    @Bindable var browser: ServerBrowser

    var body: some View {
        // The server's name in the title, Files | Processes in the toolbar, as a Mac window has them.
        Group {
            switch browser.tab {
            case .files: ServerFilesView(browser: browser)
            case .processes: ServerProcessesView(browser: browser)
            }
        }
        .navigationTitle(browser.entry.name)
        .navigationSubtitle(browser.entry.detail ?? "")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $browser.tab) {
                    Label("Files", systemImage: "folder").tag(ServerBrowser.Tab.files)
                    Label("Processes", systemImage: "cpu").tag(ServerBrowser.Tab.processes)
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleOnly)
                .fixedSize()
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
    @State private var order = [KeyPathComparator(\RemoteEntry.name)]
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
                                    browser.picked = []
                                    Task { await browser.open(browser.path) }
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
                                    .font(.system(size: 11, design: .monospaced))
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

    private var pickedEntries: [RemoteEntry] { browser.entries.filter { browser.picked.contains($0.id) } }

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
                    .disabled(pickedEntries.count != 1 || pickedEntries.first?.isFolder == true)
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
        Table(browser.shownEntries.sorted(using: order), selection: $browser.picked, sortOrder: $order) {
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
                Text(verbatim: entry.permissions).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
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
    @State private var order = [KeyPathComparator(\RemoteProcess.cpu, order: .reverse)]
    @State private var search = ""
    @State private var picked: RemoteProcess.ID?
    @State private var stopping: (process: RemoteProcess, kill: Bool)?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search, prompt: Text("PID, user or command"))
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(maxWidth: 280)
                Text("\(shown.count) processes").font(.callout).foregroundStyle(.secondary).monospacedDigit()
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
                Table(shown, selection: $picked, sortOrder: $order) {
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
                        Text(verbatim: $0.command).font(.system(size: 11, design: .monospaced)).lineLimit(1).help(Text(verbatim: $0.command))
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await browser.loadProcesses()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog(stopTitle, isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })) {
            Button(stopping?.kill == true ? "Force Stop" : "Stop", role: .destructive) {
                if let stopping { Task { await browser.signal(stopping.process.pid, kill: stopping.kill) } }
                stopping = nil
            }
        } message: {
            Text(verbatim: stopping?.process.command ?? "")
        }
    }

    private var process: RemoteProcess? { browser.processes.first { $0.pid == picked } }

    private var stopTitle: String {
        guard let stopping else { return "" }
        return String(localized: "Stop process \(stopping.process.pid) on \(browser.entry.name)?")
    }

    private var shown: [RemoteProcess] {
        let words = search.lowercased().split(separator: " ")
        let found = words.isEmpty ? browser.processes : browser.processes.filter { process in
            let text = "\(process.pid) \(process.user) \(process.command)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        return found.sorted(using: order)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A server for `~/.ssh/config`: its name in AI Studio and in `ssh <name>`, where it is, who logs in and with which key.
private struct AddServerSheet: View {
    let add: (SSHConfigFile.Host) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host = SSHConfigFile.Host(name: "", address: "")
    @State private var port = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("Name", text: $host.name, prompt: Text(verbatim: "staging"))
                TextField("Address", text: $host.address, prompt: Text(verbatim: "10.0.0.5"))
                TextField("User", text: $host.user, prompt: Text(verbatim: "root"))
                TextField("Port", text: $port, prompt: Text(verbatim: "22"))
                HStack {
                    TextField("Key", text: $host.identityFile, prompt: Text("From the SSH agent"))
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.directoryURL = URL.homeDirectory.appending(path: ".ssh")
                        panel.showsHiddenFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            let path = url.path(percentEncoded: false)
                            let home = URL.homeDirectory.path(percentEncoded: false)
                            host.identityFile = path.hasPrefix(home) ? "~/" + path.dropFirst(home.count).drop { $0 == "/" } : path
                        }
                    }
                }
            }
            .formStyle(.grouped)
            if let problem = shown.problem, !host.name.isEmpty {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(StudioColor.failure)
                    .padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    add(shown)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(shown.problem != nil)
            }
            .padding(20)
        }
        .frame(width: 440)
    }

    /// The host as typed: the address the name when none is given.
    private var shown: SSHConfigFile.Host {
        var shown = host
        shown.port = Int(port.trimmingCharacters(in: .whitespaces))
        if shown.address.trimmingCharacters(in: .whitespaces).isEmpty { shown.address = shown.name }
        return shown
    }
}
