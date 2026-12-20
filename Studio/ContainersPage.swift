import Containers
import MCPKit
import Running
import Environments
import StudioArt
import SwiftUI
import Terminals

/// Containers: what runs in a Docker Engine on this Mac — the one `docker` in Terminal uses (Colima, Docker
/// Desktop, OrbStack…) or AI Studio's own — in native tables: containers by compose project with the chosen one's
/// details and logs beside them, images and volumes.
struct ContainersPage: View {
    private enum Kind: String, CaseIterable, Identifiable {
        case containers, images, volumes
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .containers: "Containers"
            case .images: "Images"
            case .volumes: "Volumes"
            }
        }
    }

    /// AI Studio's engine the chosen one is: its x86_64 machine, or the main one.
    private var service: ContainerService { engine?.isIntel == true ? .intel : .shared }
    @State private var kind = Kind.containers
    @State private var endpoints: [DockerEndpoint] = []
    /// The engine chosen, by its socket; empty for the one Terminal uses.
    @AppStorage("ContainersEngine") private var chosenEngine = ""
    /// Until one is chosen: the first engine that answers — not a Colima whose socket is there but whose machine
    /// doesn't run, when AI Studio's own does.
    @State private var answering: String?
    @State private var version: String?
    @State private var containers: [DockerContainer] = []
    @State private var images: [DockerImage] = []
    @State private var volumes: [DockerVolume] = []
    @State private var loaded = false
    /// The engine took the connection and didn't answer: running but stuck, so restarting it is what helps.
    @State private var hung = false
    @State private var problem: String?
    @State private var busy: Set<String> = []
    /// `colima start` running for the chosen engine, and what it last said.
    @State private var startingEngine = false
    @State private var asksRestart = false
    @State private var startLine: String?
    @State private var search = ""
    @State private var picked: DockerContainer.ID?
    /// The chosen container's details at the right, shown and hidden as every page's panel (⌥⌘0).
    @AppStorage("ShowsContainerDetails") private var showsDetails = true
    @State private var order = [KeyPathComparator(\DockerContainer.name)]
    @State private var imageOrder = [KeyPathComparator(\DockerImage.created, order: .reverse)]
    @State private var volumeOrder = [KeyPathComparator(\DockerVolume.name)]
    @State private var shell: TerminalSession?
    @State private var removing: Removal?
    /// AI Studio's own engine and its settings in place of the lists: they were Settings → Docker, apart from the
    /// engines they belong with (the user, 2026-12-13).
    @AppStorage(ContainersPage.showsEngineKey) private var showsEngine = false
    static let showsEngineKey = "ContainersShowsStudioEngine"

    /// Something to delete, asked about first: those picked, or every unused one of a kind.
    private enum Removal: Identifiable {
        case containers([DockerContainer]), images([DockerImage]), volumes([DockerVolume]), unused(Kind)
        var id: String {
            switch self {
            case .containers(let list): "c" + list.map(\.id).joined()
            case .images(let list): "i" + list.map(\.id).joined()
            case .volumes(let list): "v" + list.map(\.name).joined()
            case .unused(let kind): "u" + kind.rawValue
            }
        }
        var title: String {
            switch self {
            case .containers(let list) where list.count == 1: String(localized: "Remove \(list[0].name)?")
            case .images(let list) where list.count == 1: String(localized: "Remove \(list[0].tags.first ?? String(list[0].id.dropFirst(7).prefix(12)))?")
            case .volumes(let list) where list.count == 1: String(localized: "Remove \(list[0].name)?")
            case .containers(let list): String(localized: "Remove \(list.count) containers?")
            case .images(let list): String(localized: "Remove \(list.count) images?")
            case .volumes(let list): String(localized: "Remove \(list.count) volumes?")
            case .unused(.containers): String(localized: "Remove every stopped container?")
            case .unused(.images): String(localized: "Remove every image no container uses?")
            case .unused(.volumes): String(localized: "Remove every volume no container uses?")
            }
        }
    }

    @State private var pickedImages: Set<DockerImage.ID> = []
    @State private var pickedVolumes: Set<DockerVolume.ID> = []
    /// Volumes' sizes, counted when Volumes opens and after a removal: the engine walks every volume for them.
    @State private var volumeSizes: [String: Int64] = [:]
    /// What the last clean-up freed, shown in the strip for a while.
    @State private var cleaned: String?
    /// The image a container is being made from, and the container whose ports are being changed.
    @State private var running: DockerImage?
    @State private var portsOf: DockerContainer?

    private var engine: DockerEndpoint? {
        endpoints.first { $0.id == chosenEngine } ?? endpoints.first { $0.id == answering } ?? endpoints.first
    }

    private var api: DockerAPI? { engine.map { DockerAPI(socket: $0.socket) } }
    /// The same engine asked for its lists with a short wait: a hung engine (Colima's VM that accepts the socket and
    /// never answers) left the page on Connecting… for a minute each time; actions such as Stop keep the long one.
    private var listingAPI: DockerAPI? { engine.map { DockerAPI(transport: UnixSocketTransport(socket: $0.socket, timeout: 8)) } }

    /// Whether the chosen engine is AI Studio's and isn't running, so it is offered to start.
    private var studioEngineDown: Bool { engine?.isStudio == true && service.state != .running }

    var body: some View {
        VStack(spacing: 0) {
            // What the page shows and from which engine, in a strip under the window's line: there they took the
            // middle of the toolbar, over Servers · Containers · Sandboxes, and moved it.
            controls
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .studioGlassBar()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if showsEngine {
                DockerSettings()
            } else if studioEngineDown {
                stopped
            } else if let problem, !loaded {
                unreachable(problem)
            } else if !loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .navigationTitle("Containers")
        // The page's title, what it shows and its engine on the window's line, as every page's are (docs/DESIGN.md).
        .toolbar {
            ToolbarItem(placement: .navigation) { title }
                .sharedBackgroundVisibility(.hidden)
            // As Sandboxes: no panel to show while the engine is down or not read yet.
            if kind == .containers, loaded, !studioEngineDown, !showsEngine {
                ToolbarSpacer(.flexible)
                ToolbarItem(placement: .primaryAction) {
                    PanelToggle(side: .trailing, shown: $showsDetails, help: "Show or hide the chosen container’s details (⌥⌘0)")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .task {
            #if DEBUG
            // `-StudioContainersKind images|volumes`, for screenshots.
            if let wanted = UserDefaults.standard.string(forKey: "StudioContainersKind").flatMap(Kind.init(rawValue:)) { kind = wanted }
            // `-StudioContainersKind engine` shows AI Studio's engine.
            if UserDefaults.standard.string(forKey: "StudioContainersKind") != nil { showsEngine = UserDefaults.standard.string(forKey: "StudioContainersKind") == "engine" }
            #endif
            await findEngines()
            await service.refresh()
        }
        .task(id: "\(engine?.id ?? "")|\(kind.rawValue)") {
            loaded = false
            version = nil
            while !Task.isCancelled {
                if engine?.isStudio == true { await service.refresh() }
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(item: $shell) { session in
            VStack(spacing: 0) {
                TerminalPane(session: session).frame(minWidth: 760, minHeight: 460)
                HStack {
                    Text(verbatim: session.name).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Close") {
                        session.close()
                        shell = nil
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding(10)
            }
        }
        .confirmationDialog(removing?.title ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { removal in
            Button("Remove", role: .destructive) { remove(removal) }
        } message: { removal in
            switch removal {
            case .containers: Text("Running ones stop; they are deleted, their volumes stay.")
            case .images: Text("Deleted from this engine; an image a container uses can't be, until that container is removed.")
            case .volumes: Text("Each volume is deleted with everything in it.")
            case .unused(.containers): Text("Containers that don't run are deleted; their volumes stay.")
            case .unused(.images): Text("Every image no container — running or stopped — is made from is deleted; they can be pulled again.")
            case .unused(.volumes): Text("Every volume no container mounts is deleted with its data — named ones too.")
            }
        }
        .sheet(item: $running) { image in
            if let api { RunContainerSheet(image: image, api: api, volumes: volumes.map(\.name)) { kind = .containers } }
        }
        .sheet(item: $portsOf) { container in
            if let api { ContainerPortsSheet(container: container, api: api) { picked = nil } }
        }
    }

    // MARK: Header

    /// "Containers" and, in grey, the engine's state: its version and what runs, or why it doesn't.
    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Containers").font(.headline)
            HStack(spacing: 5) {
                Circle().fill(engineColor).frame(width: 7, height: 7)
                Text(verbatim: engineLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        // Its own width: the window's line cut “Connecting…” short.
        .fixedSize()
        .padding(.leading, 4)
    }

    /// What to show, on which engine, and AI Studio's engine's settings.
    private var controls: some View {
        HStack(spacing: 8) {
            // The engine first: everything after it — the lists, their actions, the settings — is that engine's.
            engineMenu
            Picker("Show", selection: Binding(get: { showsEngine ? nil : kind }, set: { if let chosen = $0 { kind = chosen; showsEngine = false } })) {
                ForEach(Kind.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            // Settings only for an engine AI Studio runs: Colima's or Docker Desktop's are theirs (the user, 2026-12-13:
            // the gear stayed with Colima chosen).
            if engine?.isStudio == true || engine?.isIntel == true || showsEngine {
                Button { showsEngine.toggle() } label: {
                    Label("Engine Settings", systemImage: "gearshape")
                        .foregroundStyle(showsEngine ? StudioColor.accent : .primary)
                }
                .help("AI Studio’s Docker Engine and its x86_64 machine: start and stop, resources, the docker command")
            }
            if showsEngine {
                Spacer()
            } else {
                if loaded, version != nil {
                    Button(kind == .containers ? "Remove Stopped…" : "Remove Unused…") { removing = .unused(kind) }
                        .fixedSize()
                        .help(kind == .containers ? "Containers that don't run" : kind == .images ? "Images no container is made from" : "Volumes no container mounts")
                }
                if let cleaned {
                    Text(verbatim: cleaned).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                TextField("Search", text: $search, prompt: Text("Search"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
            }
        }
        .onChange(of: engine?.id) {
            if engine?.isStudio != true, engine?.isIntel != true { showsEngine = false }
        }
    }

    /// Which engine the page is about, and for Colima its restart.
    @ViewBuilder private var engineMenu: some View {
                // Each engine is its own machine with its own containers, images and volumes: the menu says which is which
                // ("Terminal's" and "AI Studio" side by side said nothing, the user, 2026-12-11).
                Menu {
                    Section("Docker engines on this Mac — each has its own containers, images and volumes") {
                        Picker("Engine", selection: Binding(get: { engine?.id ?? "" }, set: { chosenEngine = $0; picked = nil })) {
                            ForEach(endpoints) { endpoint in
                                Button {} label: {
                                    Text(verbatim: endpoint.name)
                                    Text(Self.role(of: endpoint))
                                }
                                .tag(endpoint.id)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                } label: {
                    Text(verbatim: engine.map { $0.isIntel ? String(localized: "AI Studio's x86_64 engine") : $0.isStudio ? String(localized: "AI Studio's engine") : "\($0.name) · \(String(localized: Self.shortRole(of: $0)))" } ?? String(localized: "No Docker engine"))
                }
                .fixedSize()
                .help(engine.map { Text(Self.role(of: $0)) } ?? Text("No Docker engine"))
                // Colima restarted from here, as `colima stop --force` and `colima start` would: a hung or dead machine
                // needn't take a trip to Terminal.
                if let engine, let colima = Self.colima, let profile = Self.colimaProfile(of: engine) {
                    if startingEngine {
                        ProgressView().controlSize(.small)
                    } else {
                        Menu {
                            Button("Restart \(engine.name)…", systemImage: "arrow.clockwise") { asksRestart = true }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("\(engine.name): restart its machine")
                        .confirmationDialog("Restart \(engine.name)?", isPresented: $asksRestart) {
                            Button("Restart \(engine.name)", role: .destructive) { startColima(colima, profile: profile, restart: true) }
                        } message: {
                            Text("Its machine is stopped and started again; its running containers stop. Images, volumes and their data stay.")
                        }
                    }
                }
    }

    /// What an engine is to the user, under its name in the menu.
    static func role(of endpoint: DockerEndpoint) -> LocalizedStringKey {
        if endpoint.isIntel { return "AI Studio's x86_64 machine, emulated by QEMU: many times slower, but amd64 programs run as on an Intel server and the debugger can stop them" }
        if endpoint.isStudio { return "AI Studio's own engine: its machine, for sandboxes and test services; the docker command doesn't see it" }
        if endpoint.isCurrent { return "The one the docker command in Terminal uses" }
        return "Another engine on this Mac; the docker command in Terminal uses a different one"
    }

    static func shortRole(of endpoint: DockerEndpoint) -> String.LocalizationValue {
        endpoint.isCurrent ? "docker in Terminal" : "not Terminal's"
    }

    private var engineColor: Color {
        if studioEngineDown { return .secondary }
        if problem != nil, version == nil { return StudioColor.failure }
        return version == nil ? .secondary : StudioColor.success
    }

    private var engineLine: String {
        if engine?.isStudio == true, let activity = service.activity { return activity }
        if studioEngineDown { return service.state == .stopped ? String(localized: "Stopped") : String(localized: "Not set up") }
        guard let version else { return problem == nil ? String(localized: "Connecting…") : loaded ? String(localized: "Not answering") : String(localized: "Not reachable") }
        switch kind {
        case .containers: return String(localized: "Docker \(version) · \(containers.filter(\.isRunning).count) of \(containers.count) running")
        case .images: return String(localized: "Docker \(version) · \(images.count) images")
        case .volumes: return String(localized: "Docker \(version) · \(volumes.count) volumes")
        }
    }

    /// An engine of the user's that doesn't answer, as Colima stopped: started from here where AI Studio knows how,
    /// or AI Studio's own engine used instead — no other program to install or open.
    private func unreachable(_ problem: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "shippingbox").font(.system(size: 40)).foregroundStyle(.tertiary)
            if hung {
                Text("\(engine?.name ?? "Docker") isn’t answering.").font(.title3)
                Text("It takes the connection, but nothing answers: its machine or the Docker Engine in it is stuck. A restart usually brings it back; its running containers stop.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 520)
            } else {
                Text("\(engine?.name ?? "Docker") isn’t running.").font(.title3)
                Text(verbatim: problem).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if startingEngine {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 10) {
                    if let engine, let colima = Self.colima, let profile = Self.colimaProfile(of: engine) {
                        Button(hung ? "Restart \(engine.name)" : "Start \(engine.name)") { startColima(colima, profile: profile, restart: hung) }
                            .buttonStyle(.glassProminent)
                    }
                    if let studio = endpoints.first(where: \.isStudio), studio.id != engine?.id {
                        Button("Use AI Studio’s Engine") {
                            chosenEngine = studio.id
                            picked = nil
                            if service.state != .running { Task { await service.start(manual: false) } }
                        }
                        .help("AI Studio’s own Docker Engine, set up with it: nothing else to install")
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Colima's program, where Homebrew and AI Studio's tools are.
    private static var colima: String? {
        ColimaCLI.locate(in: MCPConnection.toolPath)
    }

    /// The Colima profile an engine's socket is of (`~/.colima/<profile>/docker.sock`); nil for other engines.
    private static func colimaProfile(of engine: DockerEndpoint) -> String? {
        ColimaCLI.profile(ofSocket: engine.socket)
    }

    /// Starts Colima, or restarts it, as one would by hand when it hangs: `colima stop --force` first, then `colima start`.
    /// Its machine can die under it (Virtualization: "no longer live") while its host agent lives on; then `colima
    /// status` fails with "empty value", `colima restart` and `start` fail the same way, and only a forced stop clears
    /// it (2026-12-11). The machine's disk — images, volumes, data — stays.
    private func startColima(_ colima: String, profile: String, restart: Bool = false) {
        startingEngine = true
        Task {
            func run(_ arguments: [String]) async -> (status: Int32, output: String, timedOut: Bool) {
                await ColimaCLI.run(colima, arguments, profile: profile, path: MCPConnection.toolPath)
            }
            // A Run may be starting the profile this moment: its start is waited for, not doubled or forced to stop
            // half way (a review, 2026-12-17).
            while await ColimaEngines.shared.isStarting(profile: profile) {
                try? await Task.sleep(for: .seconds(1))
            }
            // A Start on a machine that is half there (its status fails) clears it first, as a Restart always does.
            var clearFirst = restart
            if !clearFirst { clearFirst = await run(["status"]).status != 0 }
            if clearFirst { _ = await run(["stop", "--force"]) }
            let said = await run(["start"])
            startingEngine = false
            if said.status != 0 { problem = said.output.split(separator: "\n").last.map(String.init) ?? problem }
        }
    }

    private var stopped: some View {
        let new = service.state == .notCreated || service.state == .notInstalled
        let message: LocalizedStringKey = service.isIntel
            ? (new ? "AI Studio’s x86_64 engine runs in a whole Intel machine QEMU emulates: many times slower than the main engine, but amd64 programs run there as on an Intel server and the debugger can stop them, which Rosetta can’t. Setting it up installs QEMU from Homebrew if it isn’t here, then downloads Ubuntu and Docker — a while."
                   : "Start AI Studio’s x86_64 engine to see its containers, images and volumes. It takes a few minutes to start.")
            : (new ? "AI Studio’s own Docker Engine runs in a small Linux machine on this Mac. Set it up once, then start it when you need it."
                   : "Start AI Studio’s Docker Engine to see its containers, images and volumes.")
        return EmptyPage(symbol: service.isIntel ? "cpu" : "shippingbox", title: new ? "The Engine Isn’t Set Up" : "The Engine Is Stopped", message: message) {
            if service.activity == nil {
                Button(new ? "Set Up" : (service.work?.failure != nil ? "Try Again" : "Start")) { Task { await service.start() } }
            }
            // What it does as it does it, and every line on asking; what went wrong with its log when it fails.
            if let work = service.work {
                WorkProgressView(log: work)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else if let problem = service.problem {
                Text(verbatim: problem).foregroundStyle(StudioColor.failure).font(.callout).textSelection(.enabled)
            }
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            if let problem {
                SQLProblem(text: problem).padding(.horizontal, 12).padding(.vertical, 6).fixedSize(horizontal: false, vertical: true)
            }
            switch kind {
            case .containers:
                RememberedSplit(storageKey: "ContainerDetailsShare", minLeading: 360, minTrailing: 260, defaultFraction: 0.6, panel: .trailing,
                                hidesTrailing: !showsDetails || containers.first(where: { $0.id == picked }) == nil || api == nil || engine == nil) {
                    containerTable
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let container = containers.first(where: { $0.id == picked }), let api, let engine {
                        ContainerInspector(container: container, peers: containers, select: { picked = $0 }, api: api, socket: engine.socket, busy: busy.contains(container.id),
                                           act: { act(on: container.id, $0) }, shell: { openShell(container) },
                                           remove: { removing = .containers([container]) }, ports: { portsOf = container })
                            .id(container.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
            case .images: imageTable
            case .volumes: volumeTable
            }
        }
    }

    private func matches(_ texts: String?...) -> Bool { matches(texts) }

    private func matches(_ texts: [String?]) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }

    /// Containers by compose project, those of none last, each group in the table's order.
    private var groups: [(name: String, containers: [DockerContainer])] {
        let shown = containers.filter { matches($0.name, $0.image, $0.project, $0.service, $0.ports.joined(separator: " ")) }
        let byProject = Dictionary(grouping: shown) { $0.project ?? "" }
        let named = byProject.keys.filter { !$0.isEmpty }.sorted().map { ($0, byProject[$0]!.sorted(using: order)) }
        let others = byProject[""].map { [(String(localized: "Other containers"), $0.sorted(using: order))] } ?? []
        return named + others
    }

    @ViewBuilder private var containerTable: some View {
        if containers.isEmpty {
            EmptyPage(symbol: "shippingbox", title: "No Containers", message: "Containers started with docker run or docker compose up show up here.")
        } else {
            Table(of: DockerContainer.self, selection: $picked, sortOrder: $order) {
                TableColumn("Name", value: \.name) { container in
                    HStack(spacing: 6) {
                        Circle().fill(Self.color(container.state)).frame(width: 7, height: 7)
                        Text(verbatim: container.service ?? container.name).lineLimit(1)
                    }
                    .help(container.name)
                }
                .width(min: 140, ideal: 200)
                TableColumn("Image", value: \.image) { Text(verbatim: $0.image).lineLimit(1).foregroundStyle(.secondary) }
                    .width(min: 120, ideal: 220)
                TableColumn("Status", value: \.status) { container in
                    Text(verbatim: busy.contains(container.id) ? String(localized: "Working…") : container.status).lineLimit(1)
                }
                .width(min: 100, ideal: 150)
                TableColumn("Ports") { container in
                    HStack(spacing: 6) {
                        ForEach(container.publishedPorts.prefix(3), id: \.self) { port in
                            Link(destination: URL(string: "http://localhost:\(port)")!) { Text(verbatim: "\(port)") }
                                .help("Open localhost:\(port)")
                        }
                    }
                    .font(.callout.monospacedDigit())
                }
                .width(min: 60, ideal: 110)
                TableColumn("Created", value: \.created) { Text($0.created, format: .relative(presentation: .named)).foregroundStyle(.secondary).lineLimit(1) }
                    .width(min: 80, ideal: 110)
            } rows: {
                ForEach(groups, id: \.name) { group in
                    Section {
                        ForEach(group.containers) { container in
                            TableRow(container).contextMenu { menu(container) }
                        }
                    } header: {
                        Text(verbatim: "\(group.name)  \(group.containers.filter(\.isRunning).count)/\(group.containers.count)")
                    }
                }
            }
        }
    }

    @ViewBuilder private func menu(_ container: DockerContainer) -> some View {
        if container.isRunning {
            Button("Stop") { act(on: container.id) { try await $0.stop(container.id) } }
            Button("Restart") { act(on: container.id) { try await $0.restart(container.id) } }
            if DockerCommand.executable != nil { Button("Open Shell") { openShell(container) } }
        } else {
            Button("Start") { act(on: container.id) { try await $0.start(container.id) } }
        }
        ForEach(container.publishedPorts.prefix(3), id: \.self) { port in
            Button("Open localhost:\(port)") { NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!) }
        }
        Divider()
        Button("Ports…") { portsOf = container }
        Divider()
        Button("Copy ID") { copy(container.id) }
        Button("Copy Name") { copy(container.name) }
        Divider()
        Button("Remove…", role: .destructive) { removing = .containers([container]) }
    }

    @ViewBuilder private var imageTable: some View {
        let shown = images.filter { matches($0.tags.joined(separator: " "), $0.id) }.sorted(using: imageOrder)
        if images.isEmpty {
            EmptyPage(symbol: "square.stack.3d.up", title: "No Images", message: "Images pulled or built on this engine show up here.")
        } else {
            Table(shown, selection: $pickedImages, sortOrder: $imageOrder) {
                TableColumn("Image", value: \.sortName) { image in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: image.tags.first ?? String(localized: "untagged")).lineLimit(1)
                            .foregroundStyle(image.tags.isEmpty ? .secondary : .primary)
                        if image.tags.count > 1 {
                            Text(verbatim: image.tags.dropFirst().joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .width(min: 200, ideal: 360)
                TableColumn("ID", value: \.id) { Text(verbatim: String($0.id.dropFirst(7).prefix(12))).font(.code()).foregroundStyle(.secondary) }
                    .width(min: 90, ideal: 120)
                TableColumn("In use") { image in
                    let users = containers.filter { $0.image == image.tags.first || image.tags.contains($0.image) }.count
                    Text(verbatim: users == 0 ? "" : "\(users)").monospacedDigit().foregroundStyle(.secondary)
                }
                .width(min: 50, ideal: 60)
                TableColumn("Created", value: \.created) { Text($0.created, format: .relative(presentation: .named)).foregroundStyle(.secondary) }
                    .width(min: 80, ideal: 120)
                TableColumn("Size", value: \.size) { Text(verbatim: ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file)).monospacedDigit() }
                    .width(min: 70, ideal: 90)
            }
            .contextMenu(forSelectionType: DockerImage.ID.self) { ids in
                let chosen = images.filter { ids.contains($0.id) }
                if chosen.count == 1, let image = chosen.first {
                    Button("Run…") { running = image }
                    Divider()
                    Button("Copy ID") { copy(image.id) }
                    if let tag = image.tags.first { Button("Copy Name") { copy(tag) } }
                    Divider()
                }
                if !chosen.isEmpty {
                    Button(chosen.count == 1 ? "Remove…" : "Remove \(chosen.count) Images…", role: .destructive) { removing = .images(chosen) }
                }
            } primaryAction: { ids in
                if ids.count == 1, let image = images.first(where: { ids.contains($0.id) }) { running = image }
            }
            .onDeleteCommand {
                let chosen = images.filter { pickedImages.contains($0.id) }
                if !chosen.isEmpty { removing = .images(chosen) }
            }
        }
    }

    @ViewBuilder private var volumeTable: some View {
        let shown = volumes.filter { matches([$0.name, $0.project] + users(of: $0)) }.sorted(using: volumeOrder)
        if volumes.isEmpty {
            EmptyPage(symbol: "externaldrive", title: "No Volumes", message: "Volumes containers keep their data in show up here.")
        } else {
            Table(shown, selection: $pickedVolumes, sortOrder: $volumeOrder) {
                TableColumn("Name", value: \.name) { Text(verbatim: $0.name).lineLimit(1).truncationMode(.middle) }
                    .width(min: 200, ideal: 320)
                TableColumn("Used by") { volume in
                    let users = users(of: volume)
                    Text(verbatim: users.isEmpty ? String(localized: "No container") : users.joined(separator: ", "))
                        .foregroundStyle(users.isEmpty ? StudioColor.waiting : .secondary).lineLimit(1)
                }
                .width(min: 120, ideal: 200)
                TableColumn("Compose project", value: \.projectName) { Text(verbatim: $0.project ?? "").foregroundStyle(.secondary) }
                    .width(min: 100, ideal: 140)
                TableColumn("Size") { volume in
                    Text(verbatim: volumeSizes[volume.name].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—").monospacedDigit()
                }
                .width(min: 70, ideal: 90)
                TableColumn("Driver", value: \.driver) { Text(verbatim: $0.driver).foregroundStyle(.secondary) }
                    .width(min: 60, ideal: 70)
            }
            .contextMenu(forSelectionType: DockerVolume.ID.self) { ids in
                let chosen = volumes.filter { ids.contains($0.id) }
                if chosen.count == 1, let volume = chosen.first {
                    Button("Copy Name") { copy(volume.name) }
                    Divider()
                }
                if !chosen.isEmpty {
                    Button(chosen.count == 1 ? "Remove…" : "Remove \(chosen.count) Volumes…", role: .destructive) { removing = .volumes(chosen) }
                }
            }
            .onDeleteCommand {
                let chosen = volumes.filter { pickedVolumes.contains($0.id) }
                if !chosen.isEmpty { removing = .volumes(chosen) }
            }
        }
    }

    /// The containers mounting the volume, running or not.
    private func users(of volume: DockerVolume) -> [String] {
        containers.filter { $0.volumes.contains(volume.name) }.map { $0.service ?? $0.name }
    }

    static func color(_ state: String) -> Color {
        switch state {
        case "running": StudioColor.success
        case "paused", "restarting": StudioColor.waiting
        case "dead": StudioColor.failure
        default: .secondary
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Work

    private func findEngines() async {
        let contexts = try? await DockerCommand.run(["context", "ls", "--format", "{{json .}}"])
        endpoints = DockerEndpoints.found(contexts: contexts?.status == 0 ? contexts?.output : nil, studio: ContainerService.shared.engine.socket, intel: ContainerService.intel.engine.socket)
        if !endpoints.contains(where: { $0.id == chosenEngine }) {
            answering = nil
            for endpoint in endpoints where await Self.answers(endpoint) {
                answering = endpoint.id
                break
            }
        }
        #if DEBUG
        // `-StudioContainersEngine <name>` shows that engine, for screenshots.
        if let wanted = UserDefaults.standard.string(forKey: "StudioContainersEngine"), let found = endpoints.first(where: { $0.name == wanted }) { chosenEngine = found.id }
        #endif
    }

    /// Whether the engine answers within two seconds.
    static func answers(_ endpoint: DockerEndpoint) async -> Bool {
        // A race that doesn't wait for the loser: a socket nobody answers on may not notice being cancelled.
        let answer = AsyncStream<Bool> { continuation in
            let asking = Task {
                continuation.yield((try? await DockerAPI(transport: UnixSocketTransport(socket: endpoint.socket, timeout: 3)).version()) != nil)
                continuation.finish()
            }
            let waiting = Task {
                try? await Task.sleep(for: .seconds(2))
                continuation.yield(false)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                asking.cancel()
                waiting.cancel()
            }
        }
        for await answered in answer { return answered }
        return false
    }

    private func load() async {
        guard let api = listingAPI, !studioEngineDown else { return }
        do {
            // The version is kept only with the list it came with: set at once, a quick answer to it made the window's
            // line green over a list that then didn't come (seen with Colima, 2026-12-14).
            let answered = if let version { version } else { try await api.version() }
            switch kind {
            case .containers: containers = try await api.containers()
            case .images:
                async let images = api.images()
                async let containers = api.containers()
                (self.images, self.containers) = try await (images, containers)
            case .volumes:
                async let volumes = api.volumes()
                async let containers = api.containers()
                (self.volumes, self.containers) = try await (volumes, containers)
                if volumeSizes.isEmpty, let sizes = try? await self.api?.volumeSizes() { volumeSizes = sizes }
            }
            version = answered
            problem = nil
            hung = false
            loaded = true
            #if DEBUG
            if picked == nil, let wanted = UserDefaults.standard.string(forKey: "StudioContainerPick") { picked = containers.first { $0.name.contains(wanted) }?.id }
            #endif
        } catch {
            version = nil
            hung = (error as? EngineError)?.timedOut == true
            let said = String(localized: "\(engine?.name ?? "Docker") isn’t answering: \(error.localizedDescription)")
            // With a list read before, it stays, and says it is the old one.
            problem = loaded ? said + " " + String(localized: "The list is as it was last read.") : said
        }
    }

    private func act(on id: String, _ work: @escaping (DockerAPI) async throws -> Void) {
        guard let api else { return }
        busy.insert(id)
        Task {
            do {
                try await work(api)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
            busy.remove(id)
            await load()
        }
    }

    private func remove(_ removal: Removal) {
        guard let api else { return }
        let key = removal.id
        busy.insert(key)
        Task {
            var failures: [String] = []
            var freed: DockerPruned?
            switch removal {
            case .containers(let list):
                if let picked, list.contains(where: { $0.id == picked }) { self.picked = nil }
                for container in list {
                    do { try await api.removeContainer(container.id) } catch { failures.append("\(container.name): \(error.localizedDescription)") }
                }
            case .images(let list):
                for image in list {
                    do { try await api.removeImage(image.id) } catch { failures.append("\(image.tags.first ?? String(image.id.prefix(19))): \(error.localizedDescription)") }
                }
                pickedImages = []
            case .volumes(let list):
                for volume in list {
                    do { try await api.removeVolume(volume.name) } catch { failures.append("\(volume.name): \(error.localizedDescription)") }
                }
                pickedVolumes = []
            case .unused(let kind):
                do {
                    switch kind {
                    case .containers: freed = try await api.pruneContainers()
                    case .images: freed = try await api.pruneImages()
                    case .volumes: freed = try await api.pruneVolumes()
                    }
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
            if let freed {
                cleaned = String(localized: "Removed \(freed.count) · \(ByteCountFormatter.string(fromByteCount: freed.reclaimed, countStyle: .file)) freed")
            }
            busy.remove(key)
            volumeSizes = [:]
            await load()
            try? await Task.sleep(for: .seconds(8))
            cleaned = nil
        }
    }

    private func openShell(_ container: DockerContainer) {
        guard let docker = DockerCommand.executable, let engine else { return }
        let launch = ProcessLaunch(executable: docker.path(percentEncoded: false), arguments: [
            "-H", "unix://" + engine.socket.path(percentEncoded: false), "exec", "-it", container.id,
            "sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi",
        ])
        shell = TerminalSession(name: container.name, launch: launch)
    }
}

private extension DockerImage {
    var sortName: String { tags.first ?? "~" + id }
}

private extension DockerVolume {
    var projectName: String { project ?? "" }
}

/// The chosen container beside the table: what it does in a grouped form, or its output.
private struct ContainerInspector: View {
    let container: DockerContainer
    let peers: [DockerContainer]
    let select: (String) -> Void
    let api: DockerAPI
    let socket: URL
    let busy: Bool
    let act: (@escaping (DockerAPI) async throws -> Void) -> Void
    let shell: () -> Void
    let remove: () -> Void
    let ports: () -> Void

    private enum Tab: String, CaseIterable {
        case info, logs
        var title: LocalizedStringKey { self == .info ? "Info" : "Logs" }
    }

    @State private var tab = Tab.info
    @State private var details: DockerContainerDetails?
    @State private var logs = ""
    @State private var logFilter = ""
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch tab {
            case .info: info
            case .logs: logView
            }
        }
        .task(id: container.status) {
            details = try? await api.inspect(container.id)
        }
        .task(id: tab) {
            guard tab == .logs else { return }
            while !Task.isCancelled {
                await readLogs()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(ContainersPage.color(container.state)).frame(width: 8, height: 8)
                Text(verbatim: container.name).font(.headline).lineLimit(1).textSelection(.enabled)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                    .help("Remove the container")
                    .fixedSize()
                    .accessibilityLabel("Remove")
                    .controlSize(.small)
                    .disabled(busy)
            }
            FlowLayout(spacing: 6) {
                if container.isRunning {
                    Button { act { try await $0.stop(container.id) } } label: { Label("Stop", systemImage: "stop.fill") }
                    Button { act { try await $0.restart(container.id) } } label: { Label("Restart", systemImage: "arrow.clockwise") }
                    if DockerCommand.executable != nil {
                        Button(action: shell) { Label("Shell", systemImage: "terminal") }
                    }
                } else {
                    Button { act { try await $0.start(container.id) } } label: { Label("Start", systemImage: "play.fill") }
                }
                Button(action: ports) { Label("Ports", systemImage: "point.3.connected.trianglepath.dotted") }
                    .help("Publish its ports on this Mac")
            }
            .controlSize(.small)
            .disabled(busy)
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .disabled(busy)
        }
        .padding(12)
    }

    private var info: some View {
        Form {
            Section("State") {
                LabeledContent("Status") { Text(verbatim: container.status) }
                if let health = details?.health { LabeledContent("Health") { Text(verbatim: health) } }
                if let started = details?.started, container.isRunning { LabeledContent("Started") { Text(started, format: .dateTime) } }
                if let finished = details?.finished { LabeledContent("Stopped") { Text(finished, format: .dateTime) } }
                if let code = details?.exitCode { LabeledContent("Exit code") { Text(verbatim: "\(code)").monospacedDigit() } }
                if let policy = details?.restartPolicy { LabeledContent("Restart") { Text(verbatim: policy) } }
                if let restarts = details?.restarts, restarts > 0 { LabeledContent("Restarts") { Text(verbatim: "\(restarts)").monospacedDigit() } }
            }
            if let project = container.project {
                ComposeRelationships(project: project, containers: peers, select: select)
            }
            Section("Made from") {
                LabeledContent("Image") { Text(verbatim: container.image).textSelection(.enabled) }
                if let project = container.project { LabeledContent("Compose project") { Text(verbatim: project) } }
                if container.isRunning {
                    ContainerResources(api: api, id: container.id).id(socket.path + container.id)
                }
                if !container.dependencies.isEmpty {
                    LabeledContent("Depends on") { Text(verbatim: container.dependencies.joined(separator: ", ")) }
                }
                if let service = container.service { LabeledContent("Service") { Text(verbatim: service) } }
                let command = ((details?.entrypoint ?? []) + (details?.command ?? [])).joined(separator: " ")
                if !command.isEmpty || !container.command.isEmpty {
                    LabeledContent("Command") { Text(verbatim: command.isEmpty ? container.command : command).font(.code()).textSelection(.enabled) }
                }
                if let directory = details?.workingDirectory { LabeledContent("Working folder") { Text(verbatim: directory).font(.code()) } }
                if let platform = details?.platform { LabeledContent("Platform") { Text(verbatim: platform) } }
                LabeledContent("ID") { Text(verbatim: String(container.id.prefix(12))).font(.code()).textSelection(.enabled) }
            }
            if !container.ports.isEmpty || !(details?.networks.isEmpty ?? true) {
                Section("Network") {
                    ForEach(container.ports, id: \.self) { port in
                        LabeledContent("Port") {
                            if let published = port.split(separator: "→").first.flatMap({ Int($0) }), port.contains("→") {
                                Link(destination: URL(string: "http://localhost:\(published)")!) { Text(verbatim: port) }
                            } else {
                                Text(verbatim: port).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(details?.networks ?? [], id: \.self) { network in
                        LabeledContent(network.name) { Text(verbatim: network.address).font(.code()).textSelection(.enabled) }
                    }
                }
            }
            if let mounts = details?.mounts, !mounts.isEmpty {
                Section("Mounts") {
                    ForEach(mounts, id: \.self) { mount in
                        LabeledContent(mount.destination) {
                            Text(verbatim: Self.short(mount.source) + (mount.readOnly ? " · " + String(localized: "read-only") : ""))
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(mount.source)
                        }
                    }
                }
            }
            if let names = details?.environment, !names.isEmpty {
                Section {
                    Text(verbatim: names.joined(separator: ", ")).font(.code()).foregroundStyle(.secondary).textSelection(.enabled)
                } header: {
                    Text("Environment")
                } footer: {
                    Text("Names only: the values may be secrets.").foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// An anonymous volume's 64-character name cut to 12, as docker cuts ids.
    static func short(_ source: String) -> String {
        source.count == 64 && source.allSatisfy(\.isHexDigit) ? String(source.prefix(12)) : source
    }

    private var logView: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Filter", text: $logFilter, prompt: Text("Filter"))
                    .textFieldStyle(.roundedBorder)
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(logs, forType: .string) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy the output")
                    .accessibilityLabel("Copy the output")
            }
            .controlSize(.small)
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: problem ?? (shownLogs.isEmpty ? String(localized: "No output.") : shownLogs))
                        .font(.code(-0.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .scrollIndicators(.visible)
                .onChange(of: logs) { if logFilter.isEmpty { proxy.scrollTo("end") } }
                .onAppear { proxy.scrollTo("end") }
            }
        }
    }

    private var shownLogs: String {
        let query = logFilter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return logs }
        return logs.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.localizedCaseInsensitiveContains(query) }.joined(separator: "\n")
    }

    private func readLogs() async {
        do {
            logs = try await api.logs(container.id, tail: 1000)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

private struct ContainerResources: View {
    let api: DockerAPI
    let id: String
    @State private var resources: DockerAPI.Resources?
    @State private var failure: String?

    var body: some View {
        LabeledContent("CPU / RAM") {
            if let failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(.secondary)
            } else {
                let cpu = resources?.cpuPercent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "—"
                let memory = [resources?.memory, resources?.limit].map { bytes in
                    bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory) } ?? "—"
                }
                Text(verbatim: cpu + " · " + memory.joined(separator: " / ")).monospacedDigit()
            }
        }
        .task {
            while !Task.isCancelled {
                do {
                    resources = try await api.resources(id)
                    failure = nil
                } catch { failure = error.localizedDescription }
                try? await Task.sleep(for: .seconds(failure == nil ? 4 : 30))
            }
        }
    }
}

private struct ComposeRelationships: View {
    let project: String
    let containers: [DockerContainer]
    let select: (String) -> Void

    var body: some View {
        let peers = containers.filter { $0.project == project }
        let services = Dictionary(grouping: peers) { $0.service ?? $0.name }
        let names = Set(services.keys).union(peers.flatMap(\.dependencies)).sorted()
        Section {
            DisclosureGroup("Compose dependencies") {
                ForEach(names, id: \.self) { name in
                    let instances = services[name] ?? []
                    let targets = Set(instances.flatMap(\.dependencies)).sorted()
                    VStack(alignment: .leading, spacing: 4) {
                        service(name, instances)
                        ForEach(targets, id: \.self) { target in
                            HStack {
                                Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                                service(target, services[target] ?? [])
                            }.padding(.leading, 12)
                        }
                    }
                }
            }
        }
    }

    private func service(_ name: String, _ instances: [DockerContainer]) -> some View {
        Button {
            if let first = instances.first { select(first.id) }
        } label: {
            HStack {
                Text(verbatim: name)
                Spacer()
                Text(verbatim: "\(instances.filter(\.isRunning).count)/\(instances.count)").monospacedDigit()
            }
        }.buttonStyle(.link).disabled(instances.isEmpty)
    }
}
