import AppKit
import Environments
import Observation
import Store
import StudioArt
import SwiftUI
import Terminals

/// Which sandboxes the Sandboxes page shows: Docker's or Apple's containers — or the defaults new ones of both are
/// made from, which were Settings → Sandboxes (the user, 2026-12-13: Setup and Settings mustn't both have them).
enum SandboxKind: String, CaseIterable {
    case docker, apple, defaults
    static let key = "sandboxes.kind"
}

/// The Sandboxes page: Docker Sandboxes, Apple containers or their defaults, as picked at its top.
struct SandboxesSection: View {
    let projects: ProjectList
    @AppStorage(SandboxKind.key) private var kind = SandboxKind.docker

    var body: some View {
        VStack(spacing: 0) {
            SandboxKindPicker()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch kind {
            case .docker: SandboxesPage(projects: projects)
            case .apple: AppleContainersPage(projects: projects)
            case .defaults:
                SectionPage(title: "Sandboxes", subtitle: "What new sandboxes and containers are made with") {
                    SandboxSettings()
                }
            }
        }
    }
}

/// The page's tabs, in a strip under the window's line at the left, where Providers, Local Models and Containers have
/// theirs: they stood in the window's line at its right end, cut by the window's edge (the check of 2026-12-14).
struct SandboxKindPicker: View {
    @AppStorage(SandboxKind.key) private var kind = SandboxKind.docker

    var body: some View {
        HStack(spacing: 10) {
            Picker("Sandboxes", selection: $kind) {
                Text("Docker Sandboxes").tag(SandboxKind.docker)
                Text("Apple Containers").tag(SandboxKind.apple)
                // Named for what it is: what new ones are made with, not "Defaults" of nothing said (the user, 2026-12-13).
                Text("For New Sandboxes").tag(SandboxKind.defaults)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }
}

/// Every Apple container on this Mac, AI Studio's projects' and others: a row each with its state, image, resources and
/// way out, its actions at hand — start or stop, a shell, remove — and shells in terminal tabs under the list. Beside
/// it the disk they take and AI Studio's gateway: the hosts containers reached through it, and those it blocked.
struct AppleContainersPage: View {
    let projects: ProjectList
    private let model = AppleContainersModel.shared
    @State private var selection: ContainerManager.Container.ID?
    @State private var removing: ContainerManager.Container?
    @State private var pruning = false
    @State private var pruningImages = false
    @State private var showsTerminals = true
    @AppStorage("ContainerTerminalHeight") private var terminalHeight = 280.0
    @AppStorage("ShowsContainerInspector") private var showsInspector = true
    @AppStorage(SandboxKind.key) private var kind = SandboxKind.apple

    var body: some View {
        SectionPage(title: "Sandboxes", subtitle: "Apple containers on this Mac") {
            switch model.status {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notInstalled:
                ContentUnavailableView {
                    Label("Apple’s container tool isn’t installed", systemImage: "shippingbox")
                } description: {
                    Text("Each container is a small Linux virtual machine of its own. Install container from its releases, then come back.")
                } actions: {
                    Link("Releases on GitHub", destination: URL(string: "https://github.com/apple/container/releases")!)
                }
            case .stopped(let detail):
                ContentUnavailableView {
                    Label("Apple’s container services aren’t running", systemImage: "shippingbox")
                } description: {
                    // What to do first, in words; what the service itself said after it, small.
                    VStack(spacing: 6) {
                        Text("Start them to see the containers and run agents in them.")
                        Text(verbatim: detail).font(.caption).foregroundStyle(.tertiary)
                    }
                } actions: {
                    Button("Start") { Task { await model.startSystem() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy.contains(AppleContainersModel.everything))
                    if let started = model.started { WorkProgressView(log: started) }
                }
            case .running:
                content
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
            if model.status == .running {
                PanelToggle(side: .trailing, shown: $showsInspector, help: "Show or hide the disk and the gateway (⌥⌘0)")
            }
        }
        .task {
            // Kept current while the page is open.
            var first = true
            while !Task.isCancelled {
                await model.refresh()
                #if DEBUG
                // `-StudioContainer <name>` selects it, for screenshots.
                if first, let name = UserDefaults.standard.string(forKey: "StudioContainer") { selection = name }
                #endif
                first = false
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .confirmationDialog(removing.map { String(localized: "Remove \($0.name)?") } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { container in
            Button("Remove", role: .destructive) {
                closeTerminals(container.name)
                Task { await model.remove(container.name) }
            }
        } message: { _ in
            Text("Everything inside goes with it: changes not taken to the Mac and installed tools. The folders it was made from stay.")
        }
        .confirmationDialog("Remove the stopped containers?", isPresented: $pruning) {
            Button("Remove All Stopped", role: .destructive) { Task { await model.prune() } }
        } message: {
            Text(verbatim: model.containers.filter { !$0.isRunning && !$0.isBuilder }.map(\.name).joined(separator: "\n"))
        }
        .confirmationDialog("Remove the images no container uses?", isPresented: $pruningImages) {
            Button("Remove Unused Images", role: .destructive) { Task { await model.pruneImages() } }
        } message: {
            Text("A project’s container made later builds or downloads its image again.")
        }
    }

    @ViewBuilder private var content: some View {
        if showsInspector {
            RememberedSplit(storageKey: "ContainerInspectorFraction", minLeading: 460, minTrailing: 260, defaultFraction: 0.26, panel: .trailing) {
                main
            } trailing: {
                inspector
            }
        } else {
            main
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if model.containers.isEmpty {
                ContentUnavailableView("No containers", systemImage: "shippingbox",
                                       description: Text("A project set to run in an Apple container makes its own on its page."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
            if !model.terminals.sessions.isEmpty, showsTerminals {
                VStack(spacing: 0) {
                    BottomPanelHandle(height: $terminalHeight)
                    terminals.frame(height: terminalHeight)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .clipped()
        // The terminals slide in and out as the project's run panel does, however they open or close.
        .animation(.snappy, value: showsTerminals && !model.terminals.sessions.isEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            let own = model.containers.filter { !$0.isBuilder }
            Text("\(own.count) containers · \(own.filter(\.isRunning).count) running")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = model.error {
                Label { Text(verbatim: error).lineLimit(1) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .help(Text(verbatim: error))
            }
            Spacer()
            if model.busy.contains(AppleContainersModel.everything) { ProgressView().controlSize(.small) }
            if !model.terminals.sessions.isEmpty {
                Button {
                    withAnimation(.snappy) { showsTerminals.toggle() }
                } label: {
                    Label("Terminals \(model.terminals.sessions.count)", systemImage: "terminal")
                }
                .keyboardShortcut("j")
                .help("Show or hide the terminals (⌘J)")
            }
            Button {
                pruning = true
            } label: {
                Label("Remove Stopped…", systemImage: "trash")
            }
            .disabled(!model.containers.contains { !$0.isRunning && !$0.isBuilder })
            .help("Remove every stopped container")
            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }
            .help("Refresh")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: 40)
    }

    // MARK: List

    private var list: some View {
        List(selection: $selection) {
            ForEach(model.containers) { container in
                row(container)
                    .tag(container.name)
                    .contextMenu { menu(for: container) }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: ContainerManager.Container.ID.self) { _ in
        } primaryAction: { names in
            if let name = names.first { openTerminal(name) }
        }
    }

    private func row(_ container: ContainerManager.Container) -> some View {
        HStack(spacing: 12) {
            Group {
                if model.busy.contains(container.name) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: container.isBuilder ? "hammer.fill" : "shippingbox.fill")
                        .font(.title3)
                        .foregroundStyle(container.isRunning ? StudioColor.success : Color.secondary)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: container.name).font(.code()).lineLimit(1)
                    badge(Text(verbatim: container.state), tint: container.isRunning ? StudioColor.success : .secondary)
                    if !container.isBuilder {
                        if container.usesGateway {
                            badge(Text("Gateway"), tint: StudioColor.accent)
                                .help("On a network that reaches only this Mac: it goes out through AI Studio’s gateway, under the hosts in Sandboxes → For New Sandboxes")
                        } else {
                            badge(Text("Open network"), tint: .secondary)
                                .help("Straight to the internet")
                        }
                    }
                }
                Text(verbatim: summary(of: container))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) { rowButtons(for: container) }
                .disabled(model.busy.contains(container.name))
        }
        .padding(.vertical, 5)
    }

    private func badge(_ text: Text, tint: Color) -> some View {
        text
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
    }

    /// Whose it is, its image, its processors and memory, its address.
    private func summary(of container: ContainerManager.Container) -> String {
        var parts: [String] = []
        if let owner = owner(of: container) { parts.append(owner) } else if container.isBuilder { parts.append(String(localized: "Apple’s image builder")) }
        if !container.image.isEmpty { parts.append(container.imageTitle) }
        if let cpus = container.cpus, let memory = container.memoryBytes {
            parts.append(String(localized: "\(cpus) CPU, \(ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory))"))
        }
        if let address = container.address { parts.append(address) }
        return parts.joined(separator: " · ")
    }

    private func owner(of container: ContainerManager.Container) -> String? {
        projects.projects.first { project in
            guard case .container = project.environment else { return false }
            return ProjectContainer(project: project).name == container.name
        }?.name
    }

    @ViewBuilder private func rowButtons(for container: ContainerManager.Container) -> some View {
        if container.isRunning {
            iconButton("Stop", "stop.fill") { Task { await model.stop(container.name) } }
        } else {
            iconButton("Start", "play.fill") { Task { await model.start(container.name) } }
        }
        if !container.isBuilder {
            iconButton("Open a Terminal", "terminal") { openTerminal(container.name) }
            iconButton("Remove…", "trash", tint: StudioColor.failure) { removing = container }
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

    @ViewBuilder private func menu(for container: ContainerManager.Container) -> some View {
        if container.isRunning {
            Button("Stop") { Task { await model.stop(container.name) } }
        } else {
            Button("Start") { Task { await model.start(container.name) } }
        }
        Button("Open a Terminal") { openTerminal(container.name) }
            .disabled(container.isBuilder)
        Button("Copy Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(container.name, forType: .string)
        }
        Divider()
        Button("Remove…", role: .destructive) { removing = container }
            .disabled(container.isBuilder)
    }

    // MARK: Terminals

    private func openTerminal(_ name: String) {
        guard model.containers.first(where: { $0.name == name })?.isBuilder == false else { return }
        model.terminals.open(name: name, launch: HostTerminal.container(name))
        showsTerminals = true
        Task {
            try? await Task.sleep(for: .seconds(3))
            await model.refresh()
        }
    }

    private func closeTerminals(_ name: String) {
        for session in model.terminals.sessions where session.name == name { model.terminals.close(session) }
    }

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

    // MARK: Inspector

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                gateway
                Divider().padding(.horizontal, 14)
                disk
            }
        }
    }

    private var gateway: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Gateway").font(.headline)
            let defaults = SandboxDefaults.current
            Text(defaults.containerNetwork == .open ? "New containers go straight to the internet."
                 : defaults.onlyAllowedHosts ? "New containers reach only the allowed hosts and package registries, through AI Studio’s gateway."
                 : "New containers reach every host but the blocked ones, through AI Studio’s gateway.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let port = model.gatewayPort {
                Text("Listening on port \(String(port)) for the containers’ networks only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.requests.isEmpty {
                Text("No requests through it yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 4) {
                    ForEach(model.requests.prefix(30)) { request in
                        GridRow {
                            Image(systemName: request.isAllowed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(request.isAllowed ? StudioColor.success : StudioColor.failure)
                            Text(verbatim: request.host).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Text(verbatim: "×\(request.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                .font(.caption)
            }
            Button("Hosts in Defaults…") { kind = .defaults }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private var disk: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Disk").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(model.usage) { line in
                    GridRow {
                        Text(verbatim: "\(kind(line.type)) · \(line.total)")
                        Text(bytes(line.size)).monospacedDigit()
                        Text("\(bytes(line.reclaimable)) unused").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .font(.caption)
            if !model.images.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.images) { image in
                        HStack {
                            Text(verbatim: image.title).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(bytes(image.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                .font(.caption)
            }
            Button("Remove Unused Images…") { pruningImages = true }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.images.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private func kind(_ type: String) -> String {
        switch type {
        case "images": String(localized: "Images")
        case "containers": String(localized: "Containers")
        case "volumes": String(localized: "Volumes")
        default: type
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// Apple's containers for the page, kept for the app so its terminals keep running while another page shows.
@MainActor
@Observable
final class AppleContainersModel {
    static let shared = AppleContainersModel()
    static let everything = "*"

    let terminals = TerminalList()
    private(set) var status: AppleContainers.Status?
    private(set) var containers: [ContainerManager.Container] = []
    private(set) var images: [ContainerManager.Image] = []
    private(set) var usage: [ContainerManager.Usage] = []
    private(set) var requests: [ContainerGateway.Request] = []
    private(set) var gatewayPort: UInt16?
    private(set) var busy = Set<String>()
    var error: String?

    func refresh() async {
        status = await AppleContainers.status()
        requests = ContainerGateway.shared.requests
        gatewayPort = ContainerGateway.shared.port
        guard status == .running else { return }
        do {
            let overview = try await ContainerManager.overview()
            containers = overview.containers
            images = overview.images
            usage = overview.usage
            error = nil
        } catch is CancellationError {
            // The page left or read again meanwhile: nothing went wrong.
        } catch {
            self.error = error.localizedDescription
        }
    }

    func startSystem() async {
        await shown(String(localized: "Starting Apple’s container services"), key: Self.everything) { try await AppleContainers.startSystem() }
    }

    func start(_ name: String) async {
        await shown(String(localized: "Starting \(name)"), key: name) { try await ContainerManager.start(name) }
    }

    /// The last start, with what `container` printed as it went.
    private(set) var started: WorkLog?

    /// A start shown as it goes; a finished one that went well steps aside after a moment.
    private func shown(_ title: String, key: String, _ action: @escaping @Sendable () async throws -> Void) async {
        let log = WorkLog(title)
        started = log
        busy.insert(key)
        let ok = await log.run(action)
        busy.remove(key)
        error = nil
        await refresh()
        guard ok else { return }
        try? await Task.sleep(for: .seconds(3))
        if started === log { started = nil }
    }
    func stop(_ name: String) async { await perform(name) { try await ContainerManager.stop(name) } }
    func remove(_ name: String) async { await perform(name) { try await ContainerManager.remove(name) } }
    func prune() async { await perform(Self.everything) { try await ContainerManager.prune() } }
    func pruneImages() async { await perform(Self.everything) { try await ContainerManager.pruneImages() } }

    private func perform(_ key: String, _ action: @escaping @Sendable () async throws -> Void) async {
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await action()
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }
}
