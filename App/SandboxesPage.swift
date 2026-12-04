import AppKit
import Environments
import Store
import StudioArt
import SwiftUI

/// Every Docker Sandbox on this Mac, AI Studio's projects' and others: their state, size and folders, with start,
/// stop, a shell in Terminal, the network, and removal; and the disk sbx takes — stopped sandboxes, unused images
/// and the kit builder's cache to clear.
struct SandboxesPage: View {
    let projects: ProjectList
    @State private var model = SandboxesModel()
    @State private var selection: SandboxManager.Sandbox.ID?
    @State private var removing: SandboxManager.Sandbox?
    @State private var pruning: [String]?
    @State private var clearingCache = false
    @State private var showsImages = false
    @State private var network: String?

    var body: some View {
        SectionPage(title: "Sandboxes", subtitle: "Docker Sandboxes on this Mac") {
            switch model.daemon {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notInstalled:
                ContentUnavailableView("Docker Sandboxes isn’t installed", systemImage: "shippingbox",
                                       description: Text("Install it with Homebrew: brew install docker/tap/sbx"))
            case .stopped(let detail):
                ContentUnavailableView {
                    Label("The sbx daemon isn’t running", systemImage: "shippingbox")
                } description: {
                    Text(verbatim: detail)
                } actions: {
                    Button("Start the Daemon") { Task { await model.startDaemon() } }
                        .disabled(model.busy.contains(""))
                }
            case .running:
                content
            }
        }
        .task {
            // Kept current while the page is open.
            var first = true
            while !Task.isCancelled {
                await model.refresh()
                #if DEBUG
                // `-StudioSandbox <name>` selects it, for screenshots of its details.
                if first, let name = UserDefaults.standard.string(forKey: "StudioSandbox") { selection = name }
                if first { Self.snapshot() }
                #endif
                first = false
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .confirmationDialog(removalTitle, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { sandbox in
            Button("Remove", role: .destructive) { Task { await model.remove(sandbox.name) } }
        } message: { _ in
            Text("Everything inside goes with it: changes not taken to the Mac, installed tools, its network rules. The folders it was made from stay.")
        }
        .confirmationDialog("Remove the stopped sandboxes?", isPresented: Binding(get: { pruning != nil }, set: { if !$0 { pruning = nil } }), presenting: pruning) { _ in
            Button("Remove All Stopped", role: .destructive) { Task { await model.prune() } }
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
        .sheet(item: Binding(get: { network.map(NetworkTarget.init) }, set: { network = $0?.id })) { target in
            SandboxNetworkSheet(sandbox: target.id, watch: target.watch) { network = nil }
        }
    }

    private var removalTitle: String {
        removing.map { String(localized: "Remove \($0.name)?") } ?? ""
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            table
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(alignment: .top, spacing: 0) {
                details
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                Rectangle().fill(StudioColor.hairline).frame(width: 1)
                disk
                    .frame(width: 340, alignment: .topLeading)
            }
            .frame(height: 210)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text("\(model.sandboxes.count) sandboxes · \(model.sandboxes.filter(\.isRunning).count) running")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = model.error {
                Label { Text(verbatim: error).lineLimit(1) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .help(Text(verbatim: error))
                    .textSelection(.enabled)
            }
            Spacer()
            if model.busy.contains(SandboxesModel.everything) { ProgressView().controlSize(.small) }
            Button {
                Task { pruning = await model.prunable() }
            } label: {
                Label("Remove Stopped…", systemImage: "trash")
            }
            .disabled(!model.sandboxes.contains { !$0.isRunning && !$0.isBuilder })
            .help("Remove every stopped sandbox")
            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .help("Refresh")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .frame(height: 36)
    }

    private var table: some View {
        Table(model.sandboxes, selection: $selection) {
            TableColumn("Name") { sandbox in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: sandbox.name).font(.body.monospaced())
                    if let owner = owner(of: sandbox) {
                        Text(verbatim: owner).font(.caption).foregroundStyle(.secondary)
                    } else if sandbox.isBuilder {
                        Text("sbx’s kit builder").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .width(min: 180, ideal: 260)
            TableColumn("State") { sandbox in
                HStack(spacing: 6) {
                    if model.busy.contains(sandbox.name) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(sandbox.isRunning ? StudioColor.success : StudioColor.track).frame(width: 7, height: 7)
                    }
                    Text(verbatim: sandbox.status)
                }
            }
            .width(min: 80, ideal: 90)
            TableColumn("Size") { sandbox in
                Text(sandbox.size.map { bytes($0) } ?? "—")
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 80)
            TableColumn("Last Used") { sandbox in
                if let used = sandbox.lastUsedAt {
                    Text(used, format: .relative(presentation: .named))
                } else {
                    Text(verbatim: "—")
                }
            }
            .width(min: 80, ideal: 110)
            TableColumn("Folder") { sandbox in
                Text(verbatim: sandbox.workspaces.first.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "—")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(Text(verbatim: sandbox.workspaces.joined(separator: "\n")))
            }
        }
        .contextMenu(forSelectionType: SandboxManager.Sandbox.ID.self) { names in
            if let name = names.first, let sandbox = model.sandboxes.first(where: { $0.name == name }) {
                actions(for: sandbox)
            }
        } primaryAction: { names in
            if let name = names.first { openTerminal(name) }
        }
    }

    @ViewBuilder private func actions(for sandbox: SandboxManager.Sandbox) -> some View {
        if sandbox.isRunning {
            Button("Stop") { Task { await model.stop(sandbox.name) } }
        } else {
            Button("Start") { Task { await model.start(sandbox.name) } }
        }
        Button("Open in Terminal") { openTerminal(sandbox.name) }
        Button("Network…") { network = sandbox.name }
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

    // MARK: Details

    @ViewBuilder private var details: some View {
        if let name = selection, let sandbox = model.sandboxes.first(where: { $0.name == name }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: sandbox.name).font(.headline.monospaced())
                    Spacer()
                    HStack(spacing: 12) { actionButtons(for: sandbox) }
                        .buttonStyle(.borderless)
                        .disabled(model.busy.contains(sandbox.name))
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    if let owner = owner(of: sandbox) { row("Project", owner) }
                    row("Agent", sandbox.agent)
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
            .padding(14)
            .task(id: sandbox.name) { await model.loadDetails(sandbox.name) }
        } else {
            Text("Select a sandbox to see its details. Double-click opens a shell in Terminal.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(14)
        }
    }

    @ViewBuilder private func actionButtons(for sandbox: SandboxManager.Sandbox) -> some View {
        if sandbox.isRunning {
            Button { Task { await model.stop(sandbox.name) } } label: { Label("Stop", systemImage: "stop.fill") }
        } else {
            Button { Task { await model.start(sandbox.name) } } label: { Label("Start", systemImage: "play.fill") }
        }
        Button { openTerminal(sandbox.name) } label: { Label("Terminal", systemImage: "terminal") }
        if !sandbox.isBuilder {
            Button { network = sandbox.name } label: { Label("Network", systemImage: "network") }
            Button(role: .destructive) { removing = sandbox } label: { Label("Remove", systemImage: "trash") }
                .foregroundStyle(StudioColor.failure)
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled)
        }
    }

    // MARK: Disk

    private var disk: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Disk").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(model.usage) { line in
                    GridRow {
                        Text(verbatim: "\(line.type) · \(line.count)")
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
            Divider()
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kit builder cache").font(.caption.weight(.medium))
                    Text(model.builderCache.map { String(localized: "\($0) — its disk holds 10 GB") } ?? String(localized: "Fills as kits build; a full one fails the next."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy.contains(SandboxManager.builder + "-cache") {
                    ProgressView().controlSize(.small)
                } else if model.builderCache == nil {
                    Button("Check") { Task { await model.loadBuilderCache() } }
                        .help("Starts the builder to ask")
                } else {
                    Button("Clear…") { clearingCache = true }
                }
            }
        }
        .buttonStyle(.borderless)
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

    /// A shell inside, in a Terminal window: a `.command` file Terminal runs.
    private func openTerminal(_ name: String) {
        let file = FileManager.default.temporaryDirectory.appending(path: "ai-studio-sandbox-\(name).command")
        let script = "#!/bin/sh\nclear\nexec \(SandboxManager.shellCommand(name))\n"
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
            NSWorkspace.shared.open(file)
        } catch {
            model.error = error.localizedDescription
        }
    }

    #if DEBUG
    /// `-StudioDemoSnapshot <folder>` saves its windows as `sandboxes-<n>.png` there once the page has loaded.
    private static func snapshot() {
        guard let folder = UserDefaults.standard.string(forKey: "StudioDemoSnapshot") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "sandboxes-\(index).png"))
            }
        }
    }
    #endif

    private struct NetworkTarget: Identifiable {
        let id: String
        let watch: SandboxNetworkWatch
        @MainActor init(_ name: String) {
            id = name
            watch = SandboxNetworkWatch()
            watch.sandbox = name
        }
    }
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
                    Text(verbatim: image.title).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        .help(Text(verbatim: image.names.joined(separator: "\n")))
                }
                TableColumn("Own Size") { image in
                    Text(bytes(image.uniqueSize)).monospacedDigit()
                }
                .width(80)
                TableColumn("Used By") { image in
                    Text(image.isUnused ? String(localized: "nothing") : String(localized: "\(image.containers) sandboxes"))
                        .foregroundStyle(image.isUnused ? .secondary : .primary)
                }
                .width(100)
                TableColumn("Created") { image in
                    if let created = image.createdAt { Text(created, format: .relative(presentation: .named)) }
                }
                .width(100)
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
    private(set) var daemon: DockerSandboxes.Status?
    private(set) var sandboxes: [SandboxManager.Sandbox] = []
    private(set) var usage: [SandboxManager.Usage] = []
    private(set) var images: [SandboxManager.Image] = []
    private(set) var details: [String: SandboxManager.Details] = [:]
    private(set) var builderCache: String?
    /// Sandboxes being changed by name; `everything` for page-wide work.
    private(set) var busy = Set<String>()
    var error: String?

    static let everything = "*"

    func refresh() async {
        daemon = await DockerSandboxes.status()
        guard daemon == .running else { return }
        do {
            let overview = try await SandboxManager.overview()
            sandboxes = overview.sandboxes
            usage = overview.usage
            images = overview.images
        } catch {
            self.error = error.localizedDescription
        }
    }

    func startDaemon() async {
        await work("") { try await DockerSandboxes.startDaemon() }
    }

    func start(_ name: String) async { await work(name) { try await SandboxManager.start(name) } }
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
        } catch {
            self.error = error.localizedDescription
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
