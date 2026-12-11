import Containers
import MCPKit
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

    @State private var service = ContainerService.shared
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
    @State private var order = [KeyPathComparator(\DockerContainer.name)]
    @State private var imageOrder = [KeyPathComparator(\DockerImage.created, order: .reverse)]
    @State private var volumeOrder = [KeyPathComparator(\DockerVolume.name)]
    @State private var shell: TerminalSession?
    @State private var removing: Removal?
    @Environment(\.openSettings) private var openSettings

    /// Something to delete, asked about first.
    private enum Removal: Identifiable {
        case container(DockerContainer), image(DockerImage), volume(DockerVolume)
        var id: String {
            switch self {
            case .container(let container): "c" + container.id
            case .image(let image): "i" + image.id
            case .volume(let volume): "v" + volume.name
            }
        }
        var name: String {
            switch self {
            case .container(let container): container.name
            case .image(let image): image.tags.first ?? String(image.id.dropFirst(7).prefix(12))
            case .volume(let volume): volume.name
            }
        }
    }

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
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if studioEngineDown {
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
        }
        .task {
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
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { removal in
            Button("Remove", role: .destructive) { remove(removal) }
        } message: { removal in
            switch removal {
            case .container: Text("The container stops and is deleted; its volumes stay.")
            case .image: Text("The image is deleted from this engine; containers made from it must be removed first.")
            case .volume: Text("The volume and everything in it are deleted.")
            }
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
            Picker("Show", selection: $kind) {
                ForEach(Kind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            TextField("Search", text: $search, prompt: Text("Search"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
            Picker("Engine", selection: Binding(get: { engine?.id ?? "" }, set: { chosenEngine = $0; picked = nil })) {
                ForEach(endpoints) { endpoint in
                    Text(verbatim: endpoint.isCurrent ? String(localized: "\(endpoint.name) — Terminal’s") : endpoint.name).tag(endpoint.id)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("The Docker Engine shown; Terminal’s is the one the docker command uses")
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
            if engine?.isStudio == true {
                Button { SettingsPage.docker.open(with: openSettings) } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("AI Studio’s Docker Engine: resources, start and stop")
                    .accessibilityLabel("Docker settings")
            }
        }
    }

    private var engineColor: Color {
        if studioEngineDown { return .secondary }
        if problem != nil, !loaded { return StudioColor.failure }
        return version == nil ? .secondary : StudioColor.success
    }

    private var engineLine: String {
        if engine?.isStudio == true, let activity = service.activity { return activity }
        if studioEngineDown { return service.state == .stopped ? String(localized: "Stopped") : String(localized: "Not set up") }
        guard let version else { return problem == nil ? String(localized: "Connecting…") : String(localized: "Not reachable") }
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
                            .buttonStyle(.borderedProminent)
                    }
                    if let studio = endpoints.first(where: \.isStudio), studio.id != engine?.id {
                        Button("Use AI Studio’s Engine") {
                            chosenEngine = studio.id
                            picked = nil
                            if service.state != .running { Task { await service.start() } }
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
        MCPConnection.toolPath.split(separator: ":").map { "\($0)/colima" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The Colima profile an engine's socket is of (`~/.colima/<profile>/docker.sock`); nil for other engines.
    private static func colimaProfile(of engine: DockerEndpoint) -> String? {
        guard engine.socket.path(percentEncoded: false).contains("/.colima/") else { return nil }
        return engine.socket.deletingLastPathComponent().lastPathComponent
    }

    /// Starts Colima, or restarts it, as one would by hand when it hangs: `colima stop --force` first, then `colima start`.
    /// Its machine can die under it (Virtualization: "no longer live") while its host agent lives on; then `colima
    /// status` fails with "empty value", `colima restart` and `start` fail the same way, and only a forced stop clears
    /// it (2026-12-11). The machine's disk — images, volumes, data — stays.
    private func startColima(_ colima: String, profile: String, restart: Bool = false) {
        startingEngine = true
        Task {
            let said = await Task.detached { () -> (Int32, String) in
                func run(_ arguments: [String]) -> (Int32, String) {
                    let process = Process()
                    process.executableURL = URL(filePath: colima)
                    process.arguments = arguments + ["--profile", profile]
                    var environment = ProcessInfo.processInfo.environment
                    environment["PATH"] = MCPConnection.toolPath
                    process.environment = environment
                    let pipe = Pipe()
                    process.standardOutput = pipe
                    process.standardError = pipe
                    process.standardInput = FileHandle.nullDevice
                    do { try process.run() } catch { return (-1, error.localizedDescription) }
                    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    process.waitUntilExit()
                    return (process.terminationStatus, output)
                }
                // A Start on a machine that is half there (its status fails) clears it first, as a Restart always does.
                if restart || run(["status"]).0 != 0 {
                    _ = run(["stop", "--force"])
                }
                return run(["start"])
            }.value
            startingEngine = false
            if said.0 != 0 { problem = said.1.split(separator: "\n").last.map(String.init) ?? problem }
        }
    }

    private var stopped: some View {
        let new = service.state == .notCreated || service.state == .notInstalled
        return EmptyPage(symbol: "shippingbox", title: new ? "The Engine Isn’t Set Up" : "The Engine Is Stopped",
                         message: new ? "AI Studio’s own Docker Engine runs in a small Linux machine on this Mac. Set it up once, then start it when you need it."
                                      : "Start AI Studio’s Docker Engine to see its containers, images and volumes.") {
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
                RememberedSplit(storageKey: "ContainerDetailsShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: containers.first(where: { $0.id == picked }) == nil || api == nil || engine == nil) {
                    containerTable
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let container = containers.first(where: { $0.id == picked }), let api, let engine {
                        ContainerInspector(container: container, api: api, socket: engine.socket, busy: busy.contains(container.id),
                                           act: { act(on: container.id, $0) }, shell: { openShell(container) },
                                           remove: { removing = .container(container) })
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

    private func matches(_ texts: String?...) -> Bool {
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
        Button("Copy ID") { copy(container.id) }
        Button("Copy Name") { copy(container.name) }
        Divider()
        Button("Remove…", role: .destructive) { removing = .container(container) }
    }

    @ViewBuilder private var imageTable: some View {
        let shown = images.filter { matches($0.tags.joined(separator: " "), $0.id) }.sorted(using: imageOrder)
        if images.isEmpty {
            EmptyPage(symbol: "square.stack.3d.up", title: "No Images", message: "Images pulled or built on this engine show up here.")
        } else {
            Table(shown, sortOrder: $imageOrder) {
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
                TableColumn("ID", value: \.id) { Text(verbatim: String($0.id.dropFirst(7).prefix(12))).font(.callout.monospaced()).foregroundStyle(.secondary) }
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
                if let image = images.first(where: { ids.contains($0.id) }) {
                    Button("Copy ID") { copy(image.id) }
                    if let tag = image.tags.first { Button("Copy Name") { copy(tag) } }
                    Divider()
                    Button("Remove…", role: .destructive) { removing = .image(image) }
                }
            }
        }
    }

    @ViewBuilder private var volumeTable: some View {
        let shown = volumes.filter { matches($0.name, $0.project) }.sorted(using: volumeOrder)
        if volumes.isEmpty {
            EmptyPage(symbol: "externaldrive", title: "No Volumes", message: "Volumes containers keep their data in show up here.")
        } else {
            Table(shown, sortOrder: $volumeOrder) {
                TableColumn("Name", value: \.name) { Text(verbatim: $0.name).lineLimit(1).truncationMode(.middle) }
                    .width(min: 200, ideal: 360)
                TableColumn("Compose project", value: \.projectName) { Text(verbatim: $0.project ?? "").foregroundStyle(.secondary) }
                    .width(min: 100, ideal: 180)
                TableColumn("Driver", value: \.driver) { Text(verbatim: $0.driver).foregroundStyle(.secondary) }
                    .width(min: 60, ideal: 80)
            }
            .contextMenu(forSelectionType: DockerVolume.ID.self) { ids in
                if let volume = volumes.first(where: { ids.contains($0.id) }) {
                    Button("Copy Name") { copy(volume.name) }
                    Divider()
                    Button("Remove…", role: .destructive) { removing = .volume(volume) }
                }
            }
        }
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
        endpoints = DockerEndpoints.found(contexts: contexts?.status == 0 ? contexts?.output : nil, studio: service.engine.socket)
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
            if version == nil { version = try await api.version() }
            switch kind {
            case .containers: containers = try await api.containers()
            case .images:
                async let images = api.images()
                async let containers = api.containers()
                (self.images, self.containers) = try await (images, containers)
            case .volumes: volumes = try await api.volumes()
            }
            problem = nil
            hung = false
            loaded = true
            #if DEBUG
            if picked == nil, let wanted = UserDefaults.standard.string(forKey: "StudioContainerPick") { picked = containers.first { $0.name.contains(wanted) }?.id }
            #endif
        } catch {
            version = nil
            hung = (error as? EngineError)?.timedOut == true
            problem = String(localized: "\(engine?.name ?? "Docker") isn’t answering: \(error.localizedDescription)")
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
        switch removal {
        case .container(let container):
            if picked == container.id { picked = nil }
            act(on: container.id) { try await $0.removeContainer(container.id) }
        case .image(let image): act(on: image.id) { try await $0.removeImage(image.id) }
        case .volume(let volume): act(on: volume.name) { try await $0.removeVolume(volume.name) }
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
    let api: DockerAPI
    let socket: URL
    let busy: Bool
    let act: (@escaping (DockerAPI) async throws -> Void) -> Void
    let shell: () -> Void
    let remove: () -> Void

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
            }
            HStack(spacing: 6) {
                if container.isRunning {
                    Button { act { try await $0.stop(container.id) } } label: { Label("Stop", systemImage: "stop.fill") }
                    Button { act { try await $0.restart(container.id) } } label: { Label("Restart", systemImage: "arrow.clockwise") }
                    if DockerCommand.executable != nil {
                        Button(action: shell) { Label("Shell", systemImage: "terminal") }
                    }
                } else {
                    Button { act { try await $0.start(container.id) } } label: { Label("Start", systemImage: "play.fill") }
                }
                Spacer()
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                    .help("Remove the container")
                    .accessibilityLabel("Remove")
            }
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
            Section("Made from") {
                LabeledContent("Image") { Text(verbatim: container.image).textSelection(.enabled) }
                if let project = container.project { LabeledContent("Compose project") { Text(verbatim: project) } }
                if let service = container.service { LabeledContent("Service") { Text(verbatim: service) } }
                let command = ((details?.entrypoint ?? []) + (details?.command ?? [])).joined(separator: " ")
                if !command.isEmpty || !container.command.isEmpty {
                    LabeledContent("Command") { Text(verbatim: command.isEmpty ? container.command : command).font(.callout.monospaced()).textSelection(.enabled) }
                }
                if let directory = details?.workingDirectory { LabeledContent("Working folder") { Text(verbatim: directory).font(.callout.monospaced()) } }
                if let platform = details?.platform { LabeledContent("Platform") { Text(verbatim: platform) } }
                LabeledContent("ID") { Text(verbatim: String(container.id.prefix(12))).font(.callout.monospaced()).textSelection(.enabled) }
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
                        LabeledContent(network.name) { Text(verbatim: network.address).font(.callout.monospaced()).textSelection(.enabled) }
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
                    Text(verbatim: names.joined(separator: ", ")).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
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
                        .font(.system(size: 11.5, design: .monospaced))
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
