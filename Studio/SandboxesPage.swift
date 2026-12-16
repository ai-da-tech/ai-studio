import AppKit
import Environments
import Store
import StudioArt
import SwiftUI
import Terminals

/// Every Docker Sandbox on this Mac, AI Studio's projects' and others: a row each with its state, size and folder and
/// its actions at hand — start or stop, a shell, the network, remove. Under the list the chosen one's workbench: its
/// processor, memory and traffic, its processes and its network (`SandboxWorkbench`); shells inside in terminal tabs
/// under that. Beside it the chosen one's details and the disk sbx takes: stopped sandboxes, unused images and the
/// kit builder's cache to clear.
struct SandboxesPage: View {
    let projects: ProjectList
    private let model = SandboxesModel.shared
    @State private var selection: SandboxManager.Sandbox.ID?
    @State private var removing: SandboxManager.Sandbox?
    @State private var pruning: [String]?
    @State private var clearingCache = false
    @State private var showsImages = false
    @AppStorage("SandboxWorkbenchTab") private var tab = SandboxWorkbench.Tab.processes
    @AppStorage("SandboxTerminalHeight") private var terminalHeight = 280.0
    @AppStorage("ShowsSandboxInspector") private var showsInspector = true
    /// The terminals under the list, hidden without ending their shells.
    @State private var showsTerminals = true

    var body: some View {
        SectionPage(title: "Sandboxes", subtitle: subtitle) {
            switch model.daemon {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notInstalled:
                ContentUnavailableView("Docker Sandboxes isn’t installed", systemImage: "checkerboard.shield",
                                       description: Text("Install it with Homebrew: brew install docker/tap/sbx"))
            case .stopped(let detail):
                ContentUnavailableView {
                    Label("The sbx daemon isn’t running", systemImage: "checkerboard.shield")
                } description: {
                    // sbx says just "stopped" when nothing is wrong: what to do says more.
                    if ["", "stopped"].contains(detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                        Text("Start it to see the sandboxes and run agents in them.")
                    } else {
                        Text(verbatim: detail)
                    }
                } actions: {
                    Button("Start the Daemon") { Task { await model.startDaemon() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy.contains(""))
                    if let started = model.started { WorkProgressView(log: started) }
                }
            case .running:
                content
                    // A sandbox starting: what sbx prints, above the list.
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let started = model.started {
                            WorkProgressView(log: started)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .animation(.snappy, value: model.started == nil)
            }
        } accessory: {
            if model.daemon == .running, !model.needsLogin { actions }
            if model.daemon == .running {
                PanelToggle(side: .trailing, shown: $showsInspector, help: "Show or hide the details and the disk (⌥⌘0)")
            }
        }
        .task {
            // Kept current while the page is open.
            var first = true
            while !Task.isCancelled {
                await model.refresh()
                #if DEBUG
                // `-StudioSandbox <name>` selects it, for screenshots of its details; `-StudioSandboxTerminal <name>`
                // opens a shell in it.
                if first, let name = UserDefaults.standard.string(forKey: "StudioSandbox") { selection = name }
                if first, let name = UserDefaults.standard.string(forKey: "StudioSandboxTerminal") { openTerminal(name) }
                if first { Self.snapshot() }
                // `-StudioSheet sandboxImages|sandboxNetwork` opens the images or the first sandbox's network.
                if first, DebugSheet.wants("sandboxImages") { showsImages = true }
                if first, DebugSheet.wants("sandboxNetwork") { showNetwork(of: model.sandboxes.first?.name ?? "demo") }
                #endif
                first = false
                // The first running sandbox chosen, so its workbench shows at once.
                if selection == nil || !model.sandboxes.contains(where: { $0.name == selection }) {
                    selection = model.sandboxes.first { $0.isRunning && !$0.isBuilder }?.name ?? model.sandboxes.first { !$0.isBuilder }?.name
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .confirmationDialog(removalTitle, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { sandbox in
            Button("Remove", role: .destructive) {
                closeTerminals(sandbox.name)
                Task { await model.remove(sandbox.name) }
            }
        } message: { _ in
            Text("Everything inside goes with it: changes not taken to the Mac, installed tools, its network rules. The folders it was made from stay.")
        }
        .confirmationDialog("Remove the stopped sandboxes?", isPresented: Binding(get: { pruning != nil }, set: { if !$0 { pruning = nil } }), presenting: pruning) { names in
            Button("Remove All Stopped", role: .destructive) {
                names.forEach(closeTerminals)
                Task { await model.prune() }
            }
        } message: { names in
            Text(verbatim: names.joined(separator: "\n"))
        }
        .confirmationDialog("Clear the kit builder’s cache?", isPresented: $clearingCache) {
            Button("Clear Cache", role: .destructive) { Task { await model.clearBuilderCache() } }
        } message: {
            Text("Sandboxes and the kits they have stay. The next kit sbx builds starts from scratch, downloading what it needs again.")
        }
        .sheet(isPresented: $showsImages) {
            SandboxImagesSheet(model: model) { showsImages = false }
        }
    }

    private var removalTitle: String {
        removing.map { String(localized: "Remove \($0.name)?") } ?? ""
    }

    @ViewBuilder private var content: some View {
        if showsInspector {
            RememberedSplit(storageKey: "SandboxInspectorFraction", minLeading: 460, minTrailing: 260, defaultFraction: 0.24, panel: .trailing) {
                main
            } trailing: {
                inspector
            }
        } else {
            main
        }
    }

    /// The list, with the terminals under it.
    private var main: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                errorBand(error)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if model.needsLogin {
                ContentUnavailableView {
                    Label("sbx isn’t signed in to Docker", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text("Its sign-in has run out, so it can’t list or make sandboxes. Sign in again in Terminal, then come back.")
                } actions: {
                    Button("Sign In in Terminal…") {
                        if let script = try? DockerSandboxes.loginScript() { NSWorkspace.shared.open(script) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.sandboxes.isEmpty {
                ContentUnavailableView("No sandboxes", systemImage: "checkerboard.shield",
                                       description: Text("A project set to run in a Docker Sandbox makes its own when it opens."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let chosen {
                list
                    .frame(height: listHeight)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                SandboxWorkbench(sandbox: chosen, tab: $tab) { Task { await model.start(chosen.name) } }
                    .id(chosen.name)
            } else {
                list
            }
            if !model.terminals.sessions.isEmpty, showsTerminals {
                VStack(spacing: 0) {
                    BottomPanelHandle(height: $terminalHeight)
                    terminals
                        .frame(height: terminalHeight)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .clipped()
        // The terminals slide in and out as the project's run panel does, however they open or close.
        .animation(.snappy, value: showsTerminals && !model.terminals.sessions.isEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var chosen: SandboxManager.Sandbox? {
        selection.flatMap { name in model.sandboxes.first { $0.name == name && !$0.isBuilder } }
    }

    /// The list over the workbench: its rows, up to five, the workbench below taking the rest.
    private var listHeight: CGFloat {
        CGFloat(min(max(model.sandboxes.count, 1), 5)) * 48 + 12
    }

    /// The chosen sandbox's details and the disk sbx takes.
    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                details
                Divider().padding(.horizontal, 14)
                disk
            }
        }
    }

    /// How many there are and how many run, once the daemon answers.
    private var subtitle: LocalizedStringKey {
        model.daemon == .running && !model.needsLogin
            ? "\(model.sandboxes.count) sandboxes · \(model.sandboxes.filter(\.isRunning).count) running"
            : "Docker Sandboxes on this Mac"
    }

    /// The page's actions on the window's line: what is going on, the terminals, removing the stopped ones, Refresh.
    private var actions: some View {
        HStack(spacing: 8) {
            if model.busy.contains(SandboxesModel.everything) { ProgressView().controlSize(.small) }
            if !model.terminals.sessions.isEmpty {
                Button {
                    withAnimation(.snappy) { showsTerminals.toggle() }
                } label: {
                    Label("Terminals \(model.terminals.sessions.count)", systemImage: "terminal")
                        .labelStyle(.titleAndIcon)
                }
                .keyboardShortcut("j")
                .help("Show or hide the terminals (⌘J)")
            }
            Button {
                Task { pruning = await model.prunable() }
            } label: {
                Label("Remove Stopped…", systemImage: "trash")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!model.sandboxes.contains { !$0.isRunning && !$0.isBuilder })
            .help("Remove every stopped sandbox")
            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
            }
            .help("Refresh")
        }
    }

    /// What sbx last refused, over the list only while it stands.
    private func errorBand(_ error: String) -> some View {
        Label { Text(verbatim: error).lineLimit(2) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(.callout)
            .foregroundStyle(StudioColor.failure)
            .help(Text(verbatim: error))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
    }

    // MARK: List

    private var list: some View {
        List(selection: $selection) {
            ForEach(model.sandboxes) { sandbox in
                row(sandbox)
                    .tag(sandbox.name)
                    .contextMenu { menu(for: sandbox) }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: SandboxManager.Sandbox.ID.self) { _ in
        } primaryAction: { names in
            if let name = names.first { openTerminal(name) }
        }
    }

    private func row(_ sandbox: SandboxManager.Sandbox) -> some View {
        HStack(spacing: 12) {
            Group {
                if model.busy.contains(sandbox.name) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: sandbox.isBuilder ? "hammer.fill" : "shippingbox.fill")
                        .font(.title3)
                        .foregroundStyle(sandbox.isRunning ? StudioColor.success : Color.secondary)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: sandbox.name).font(.code()).lineLimit(1)
                    Text(Self.statusTitle(sandbox.status))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(sandbox.isRunning ? StudioColor.success.opacity(0.18) : Color.secondary.opacity(0.15)))
                        .foregroundStyle(sandbox.isRunning ? StudioColor.success : Color.secondary)
                }
                Text(verbatim: summary(of: sandbox))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: sandbox.workspaces.joined(separator: "\n")))
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) { rowButtons(for: sandbox) }
                .disabled(model.busy.contains(sandbox.name))
        }
        .padding(.vertical, 5)
    }

    /// What a row says under the name: whose it is, its size, when it was last used, its folder.
    private func summary(of sandbox: SandboxManager.Sandbox) -> String {
        var parts: [String] = []
        if let owner = owner(of: sandbox) { parts.append(owner) } else if sandbox.isBuilder { parts.append(String(localized: "sbx’s kit builder")) }
        if let size = sandbox.size { parts.append(bytes(size)) }
        if let used = sandbox.lastUsedAt { parts.append(String(localized: "used \(used.formatted(.relative(presentation: .named)))")) }
        if let folder = sandbox.workspaces.first { parts.append((folder as NSString).abbreviatingWithTildeInPath) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func rowButtons(for sandbox: SandboxManager.Sandbox) -> some View {
        if sandbox.isRunning {
            iconButton("Stop", "stop.fill") { Task { await model.stop(sandbox.name) } }
        } else {
            iconButton("Start", "play.fill") { Task { await model.start(sandbox.name) } }
        }
        iconButton("Open a Terminal", "terminal") { openTerminal(sandbox.name) }
        if !sandbox.isBuilder {
            iconButton("Network", "network") { showNetwork(of: sandbox.name) }
            iconButton("Remove…", "trash", tint: StudioColor.failure) { removing = sandbox }
        }
    }

    private func iconButton(_ title: LocalizedStringKey, _ symbol: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 16, height: 14)
                .foregroundStyle(tint ?? Color.primary)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }

    @ViewBuilder private func menu(for sandbox: SandboxManager.Sandbox) -> some View {
        if sandbox.isRunning {
            Button("Stop") { Task { await model.stop(sandbox.name) } }
        } else {
            Button("Start") { Task { await model.start(sandbox.name) } }
        }
        Button("Open a Terminal") { openTerminal(sandbox.name) }
        Button("Network") { showNetwork(of: sandbox.name) }
            .disabled(sandbox.isBuilder)
        if let folder = sandbox.workspaces.first {
            Button("Show Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: folder)]) }
        }
        Button("Copy Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sandbox.name, forType: .string)
        }
        Divider()
        Button("Remove…", role: .destructive) { removing = sandbox }
            .disabled(sandbox.isBuilder)
    }

    // MARK: Terminals

    private var terminals: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                TerminalControls(list: model.terminals, profiles: [])
                Button {
                    for session in model.terminals.sessions { model.terminals.close(session) }
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .help("Close every terminal")
                .accessibilityLabel("Close every terminal")
                .padding(.leading, 12)
                Button {
                    withAnimation(.snappy) { showsTerminals = false }
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Hide the terminals; their shells keep running (⌘J)")
                .accessibilityLabel("Hide the terminals")
                .padding(.horizontal, 12)
            }
            .buttonStyle(.borderless)
            .frame(height: 30)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            TerminalArea(list: model.terminals)
        }
        .background(.quaternary.opacity(0.15))
    }

    /// A shell in the sandbox, in a tab under the list; sbx starts the sandbox if it is stopped.
    private func openTerminal(_ name: String) {
        let folder = model.sandboxes.first { $0.name == name }?.workspaces.first
        model.terminals.open(name: name, launch: HostTerminal.sandbox(name, in: folder))
        showsTerminals = true
        // Starting it shows in its row soon after.
        Task {
            try? await Task.sleep(for: .seconds(3))
            await model.refresh()
        }
    }

    /// The sandbox's Network tab under the list.
    private func showNetwork(of name: String) {
        selection = name
        tab = .network
    }

    /// Ends the shells in a sandbox about to go.
    private func closeTerminals(_ name: String) {
        for session in model.terminals.sessions where session.name == name { model.terminals.close(session) }
    }

    // MARK: Details

    @ViewBuilder private var details: some View {
        if let name = selection, let sandbox = model.sandboxes.first(where: { $0.name == name }) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: sandbox.name).font(.code(0, weight: .semibold)).textSelection(.enabled)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    if let owner = owner(of: sandbox) { row("Project", owner) }
                    row("Agent", sandbox.agent)
                    if let size = sandbox.size { row("Size", bytes(size)) }
                    if !sandbox.workspaces.isEmpty { row("Folders", sandbox.workspaces.joined(separator: "\n")) }
                    if let cpus = sandbox.cpus, let memory = sandbox.memoryMiB {
                        row("Resources", String(localized: "\(cpus) CPUs, \(bytes(Int64(memory) << 20, memory: true))"))
                    }
                    if let created = sandbox.createdAt { row("Created", created.formatted(date: .abbreviated, time: .shortened)) }
                    if let more = model.details[sandbox.name] {
                        if let image = more.image { row("Image", image) }
                        let kits = more.kits.filter { !$0.hasPrefix("docker.io/sbx/") }
                        if !kits.isEmpty { row("Kits", kits.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")) }
                        if let network = more.network { row("Network policy", network) }
                    }
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .task(id: sandbox.name) { await model.loadDetails(sandbox.name) }
        } else {
            Text("Select a sandbox to see its details. Double-click opens a shell in it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled)
        }
    }

    /// sbx's state of a sandbox in the UI's language; one it doesn't know stays as sbx says it.
    static func statusTitle(_ status: String) -> String {
        switch status.lowercased() {
        case "running": String(localized: "running", comment: "A sandbox's state")
        case "stopped": String(localized: "stopped", comment: "A sandbox's state")
        case "creating": String(localized: "creating", comment: "A sandbox's state")
        case "paused": String(localized: "paused", comment: "A sandbox's state")
        default: status
        }
    }

    /// A line of `docker system df` named in the UI's language.
    static func usageTitle(_ type: String) -> String {
        switch type {
        case "Images": String(localized: "Images")
        case "Containers": String(localized: "Containers")
        case "Local Volumes": String(localized: "Volumes")
        case "Build Cache": String(localized: "Build cache")
        default: type
        }
    }

    // MARK: Disk

    private var disk: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Disk").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(model.usage) { line in
                    GridRow {
                        Text(verbatim: "\(Self.usageTitle(line.type)) · \(line.count)")
                        Text(bytes(line.size)).monospacedDigit()
                        Text("\(bytes(line.reclaimable)) unused")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .font(.caption)
            let unused = model.images.filter(\.isUnused)
            Button {
                showsImages = true
            } label: {
                Label(unused.isEmpty ? String(localized: "Images…")
                      : String(localized: "Images… \(unused.count) unused, \(bytes(unused.reduce(0) { $0 + $1.uniqueSize }))"),
                      systemImage: "square.stack.3d.up")
            }
            .disabled(model.images.isEmpty)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Kit builder cache").font(.caption.weight(.medium))
                Text(model.builderCache.map { String(localized: "\($0) — its disk holds 10 GB") } ?? String(localized: "Fills as kits build; a full one fails the next."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if model.busy.contains(SandboxManager.builder + "-cache") {
                        ProgressView().controlSize(.small)
                    } else if model.builderCache == nil {
                        Button("Check") { Task { await model.loadBuilderCache() } }
                            .help("Starts the builder to ask")
                    } else {
                        Button("Clear…") { clearingCache = true }
                    }
                }
                .disabled(!model.sandboxes.contains(where: \.isBuilder))
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(14)
    }

    // MARK: Helpers

    /// The AI Studio project a sandbox belongs to: its own, or an agent's beside it.
    private func owner(of sandbox: SandboxManager.Sandbox) -> String? {
        for project in projects.projects {
            guard case .sandbox = project.environment else { continue }
            let name = ProjectSandbox(project: project).name
            if sandbox.name == name { return project.name }
            if sandbox.name.hasPrefix(name + "-") {
                return String(localized: "\(project.name), \(String(sandbox.name.dropFirst(name.count + 1))) agent")
            }
        }
        return nil
    }

    #if DEBUG
    /// `-StudioDemoSnapshot <folder>` saves its windows as `sandboxes-<n>.png` there once the page has loaded.
    private static func snapshot() {
        guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "sandboxes-\(index).png"))
            }
        }
    }
    #endif
}


/// sbx's images: the agents' templates and the kits assembled for sandboxes. Unused ones can go; sbx assembles a
/// kit's image again when a sandbox needs it.
private struct SandboxImagesSheet: View {
    let model: SandboxesModel
    let finish: () -> Void
    @State private var selection = Set<SandboxManager.Image.ID>()
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Sandbox Images", subtitle: "What sandboxes are made from")
            Divider()
            Table(model.images, selection: $selection) {
                TableColumn("Image") { image in
                    Text(verbatim: image.title).font(.code()).lineLimit(1).truncationMode(.middle)
                        .help(Text(verbatim: image.names.joined(separator: "\n")))
                }
                TableColumn("Own Size") { image in
                    Text(bytes(image.uniqueSize)).monospacedDigit()
                }
                .width(min: 80, ideal: 110)
                TableColumn("Used By") { image in
                    Text(image.isUnused ? String(localized: "nothing") : String(localized: "\(image.containers) sandboxes"))
                        .foregroundStyle(image.isUnused ? .secondary : .primary)
                }
                .width(100)
                TableColumn("Created") { image in
                    if let created = image.createdAt { Text(created, format: .relative(presentation: .named)) }
                }
                .width(min: 100, ideal: 130)
            }
            .frame(minHeight: 320)
            Divider()
            HStack {
                Button("Select Unused") { selection = Set(model.images.filter(\.isUnused).map(\.id)) }
                if model.busy.contains(SandboxesModel.everything) { ProgressView().controlSize(.small) }
                Spacer()
                Button("Remove…", role: .destructive) { confirming = true }
                    .disabled(selected.isEmpty)
                Button("Done", action: finish).keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 640, height: 480)
        .confirmationDialog("Remove \(selected.count) images?", isPresented: $confirming) {
            Button("Remove", role: .destructive) {
                Task {
                    await model.remove(images: selected)
                    selection = []
                }
            }
        } message: {
            Text("Frees about \(bytes(selected.reduce(0) { $0 + $1.uniqueSize })). An image a sandbox uses can’t go; sbx fetches or assembles an image again when a new sandbox needs it.")
        }
    }

    private var selected: [SandboxManager.Image] { model.images.filter { selection.contains($0.id) } }
}

@MainActor @Observable
final class SandboxesModel {
    /// One for the app, so the page's terminals keep running while another page shows.
    static let shared = SandboxesModel()

    /// Shells in sandboxes, in tabs under the list.
    let terminals = TerminalList()
    private(set) var daemon: DockerSandboxes.Status?
    private(set) var sandboxes: [SandboxManager.Sandbox] = []
    private(set) var usage: [SandboxManager.Usage] = []
    private(set) var images: [SandboxManager.Image] = []
    private(set) var details: [String: SandboxManager.Details] = [:]
    private(set) var builderCache: String?
    /// Sandboxes being changed by name; `everything` for page-wide work.
    private(set) var busy = Set<String>()
    var error: String?
    /// The last start, with what sbx printed as it went.
    private(set) var started: WorkLog?
    /// sbx answered that it isn't signed in to Docker.
    private(set) var needsLogin = false

    static let everything = "*"

    /// Whether the error shown is a read's that failed: the next read that goes through takes it away, unlike a
    /// change's that failed.
    private var readFailed = false

    func refresh() async {
        daemon = await DockerSandboxes.status()
        guard daemon == .running else { return }
        do {
            let overview = try await SandboxManager.overview()
            sandboxes = overview.sandboxes
            usage = overview.usage
            images = overview.images
            needsLogin = false
            if readFailed { error = nil; readFailed = false }
        } catch is CancellationError {
            // The page left or read again meanwhile: nothing went wrong ("Swift.CancellationError error 1" was shown,
            // the user, 2026-12-15).
        } catch {
            needsLogin = (error as? DockerSandboxes.Failure)?.needsLogin == true
            if !needsLogin {
                self.error = error.localizedDescription
                readFailed = true
            }
        }
    }

    func startDaemon() async {
        await shown(String(localized: "Starting the sbx daemon"), key: "") { try await DockerSandboxes.startDaemon() }
    }

    func start(_ name: String) async {
        await shown(String(localized: "Starting \(name)"), key: name) { try await SandboxManager.start(name) }
    }

    /// A start shown as it goes, sbx's lines with it; a finished one that went well steps aside after a moment.
    private func shown(_ title: String, key: String, _ change: @escaping @Sendable () async throws -> Void) async {
        let log = WorkLog(title)
        started = log
        busy.insert(key)
        let ok = await log.run(change)
        busy.remove(key)
        error = nil
        await refresh()
        guard ok else { return }
        try? await Task.sleep(for: .seconds(3))
        if started === log { started = nil }
    }
    func stop(_ name: String) async { await work(name) { try await SandboxManager.stop(name) } }
    func remove(_ name: String) async { await work(name) { try await SandboxManager.remove(name) } }

    func loadDetails(_ name: String) async {
        if let found = try? await SandboxManager.details(name) { details[name] = found }
    }

    func prunable() async -> [String]? {
        do {
            let names = try await SandboxManager.prunable()
            if names.isEmpty { error = String(localized: "No stopped sandbox can be removed.") }
            return names.isEmpty ? nil : names
        } catch is CancellationError {
            return nil
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func prune() async { await work(Self.everything) { try await SandboxManager.prune() } }

    func remove(images: [SandboxManager.Image]) async {
        busy.insert(Self.everything)
        let failures = await SandboxManager.remove(images: images)
        busy.remove(Self.everything)
        error = failures.isEmpty ? nil : failures.joined(separator: "\n")
        await refresh()
    }

    func loadBuilderCache() async {
        await work(SandboxManager.builder + "-cache") {
            builderCache = try await SandboxManager.builderCache() ?? "0B"
        }
    }

    func clearBuilderCache() async {
        await work(SandboxManager.builder + "-cache") {
            try await SandboxManager.clearBuilderCache()
            builderCache = try await SandboxManager.builderCache() ?? "0B"
        }
    }

    /// Runs a change, shows what went wrong, and reads everything again.
    private func work(_ key: String, _ change: () async throws -> Void) async {
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await change()
            error = nil
            readFailed = false
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
            readFailed = false
        }
        await refresh()
    }
}

/// A size as Finder writes it, with a digit even for nothing ("0 bytes", not "Zero KB").
private func bytes(_ count: Int64, memory: Bool = false) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = memory ? .memory : .file
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: count)
}
