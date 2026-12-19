import AppKit
import Running
import StudioArt
import SwiftUI

/// A container to build and run from the project, edited by hand: kept as VS Code's `docker-build` and
/// `docker-run` tasks in `.vscode/tasks.json`, so the Run menu here and VS Code run the same thing.
struct ContainerRunSheet: View {
    let runs: ProjectRuns
    let original: ContainerRun
    /// The label the run had, nil for a new one.
    let oldLabel: String?
    @Environment(\.dismiss) private var dismiss
    @State private var run = ContainerRun(label: "")
    @State private var ports: [PortRow] = []
    @State private var environment: [PairRow] = []
    @State private var volumes: [VolumeRow] = []
    @State private var hosts: [PairRow] = []
    @State private var engine = Engine.terminal
    @State private var saving = false
    @State private var problem: String?
    @State private var confirmingRemove = false
    @State private var debugs = false
    @State private var program = ""
    @State private var debugPort = "2345"
    @State private var sources: [PairRow] = []
    @State private var language = ContainerRun.Debug.Language.go
    @State private var debuggerBuilds: [String] = []

    /// AI Studio's own Docker Engine, in its Linux machine: its socket on this Mac.
    static let ownEngine = "unix://${env:HOME}/.ai-studio/lima/docker/sock/docker.sock"
    /// AI Studio's x86_64 engine, a whole Intel machine QEMU emulates: slower, but a debugger stops amd64 programs there.
    static let intelEngine = "unix://${env:HOME}/.ai-studio/lima/docker-amd64/sock/docker.sock"

    enum Engine: Hashable { case terminal, own, intel, other }

    /// Whether amd64 runs through Rosetta here, where Delve's breakpoints are passed by.
    private var amd64ThroughRosetta: Bool { run.platform == "linux/amd64" && engine != .intel }

    struct PortRow: Identifiable { let id = UUID(); var host = ""; var container = ""; var udp = false }
    struct PairRow: Identifiable { let id = UUID(); var key = ""; var value = "" }
    struct VolumeRow: Identifiable { let id = UUID(); var local = ""; var container = ""; var readOnly = false }

    private var workspace: String { runs.tasksFolder ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: oldLabel == nil ? "New Container Configuration" : "Container Configuration",
                        subtitle: "Kept in .vscode/tasks.json as VS Code’s docker-build and docker-run tasks, so VS Code runs it the same way")
            Form {
                Section {
                    TextField("Name", text: $run.label, prompt: Text("crypto-api"))
                    Picker("Image", selection: $run.builds) {
                        Text("Build from a Dockerfile").tag(true)
                        Text("Run an image as it is").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if run.builds {
                        pathField("Dockerfile", text: $run.dockerfile, folder: false)
                        pathField("Context", text: $run.context, folder: true)
                        TextField("Image name", text: $run.image, prompt: Text("crypto-api"))
                        TextField("Target stage", text: $run.target, prompt: Text("The last one"))
                    } else {
                        TextField("Image", text: $run.image, prompt: Text(verbatim: "nginx:1.29"))
                    }
                    Picker("Architecture", selection: $run.platform) {
                        Text("The engine’s own").tag("")
                        Text("arm64 — this Mac’s").tag("linux/arm64")
                        Text(engine == .intel ? "amd64 — Intel" : "amd64 — Intel, through Rosetta").tag("linux/amd64")
                    }
                    Picker("Engine", selection: $engine) {
                        Text("The one docker uses in Terminal").tag(Engine.terminal)
                        Text("AI Studio’s engine").tag(Engine.own)
                        Text("AI Studio’s x86_64 engine (QEMU)").tag(Engine.intel)
                        Text("Other…").tag(Engine.other)
                    }
                    if engine == .other {
                        TextField("DOCKER_HOST", text: $run.dockerHost, prompt: Text(verbatim: "unix:///path/to/docker.sock")).font(.code())
                    }
                } footer: {
                    if run.builds {
                        Text("Paths are the project’s: ${workspaceFolder} is the repository. The context is the folder the Dockerfile’s COPY lines read from.")
                    }
                }

                Section {
                    ForEach($ports) { $row in
                        HStack(spacing: 8) {
                            TextField("This Mac", text: $row.host, prompt: Text("Any")).labelsHidden().frame(width: 90)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("Inside", text: $row.container, prompt: Text("Port")).labelsHidden().frame(width: 90)
                            Toggle("UDP", isOn: $row.udp).toggleStyle(.checkbox)
                            Spacer()
                            remove { ports.removeAll { $0.id == row.id } }
                        }
                    }
                    // Two actions apart: side by side as plain text they read as one phrase.
                    HStack {
                        Button("Add Port", systemImage: "plus") { ports.append(PortRow()) }
                        Spacer()
                        if run.builds {
                            Button("From the Dockerfile’s EXPOSE", systemImage: "doc.text.magnifyingglass") { Task { await exposed() } }
                        }
                    }
                    .buttonStyle(.borderless)
                } header: {
                    Text("Ports · localhost on this Mac → inside")
                } footer: {
                    Text("A port left empty on this Mac’s side gets one Docker picks.")
                }

                if !candidates.isEmpty {
                    Section {
                        ForEach(candidates, id: \.label) { candidate in
                            Toggle(isOn: Binding(get: { run.dependsOn.contains(candidate.label) },
                                                 set: { on in
                                                     run.dependsOn.removeAll { $0 == candidate.label }
                                                     if on { run.dependsOn.append(candidate.label) }
                                                 })) {
                                Text(verbatim: candidate.title)
                            }
                        }
                    } header: {
                        Text("Start first")
                    } footer: {
                        Text("Each starts in the background and is waited for until its ports answer, then this container starts. They keep running when it stops.")
                    }
                }

                Section("Environment") {
                    pairs($environment, key: "KEY", value: "value")
                    Button("Add Variable", systemImage: "plus") { environment.append(PairRow()) }.buttonStyle(.borderless)
                    TextField("Env files", text: Binding(get: { run.envFiles.joined(separator: ", ") },
                                                         set: { run.envFiles = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                              prompt: Text(verbatim: "${workspaceFolder}/.env"))
                }

                Section {
                    ForEach($volumes) { $row in
                        HStack(spacing: 8) {
                            TextField("On this Mac", text: $row.local, prompt: Text("Folder or volume name")).labelsHidden().font(.code())
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("Inside", text: $row.container, prompt: Text(verbatim: "/data")).labelsHidden().font(.code())
                            Toggle("Read only", isOn: $row.readOnly).toggleStyle(.checkbox)
                            remove { volumes.removeAll { $0.id == row.id } }
                        }
                    }
                    Button("Add Volume", systemImage: "plus") { volumes.append(VolumeRow()) }.buttonStyle(.borderless)
                } header: {
                    Text("Volumes")
                }

                Section {
                    TextField("Container name", text: $run.containerName, prompt: Text("Docker picks one"))
                    TextField("Command", text: $run.command, prompt: Text("The image’s own"))
                    TextField("Network", text: $run.network, prompt: Text("The default bridge"))
                    pairs($hosts, key: "host.docker.internal", value: "host-gateway")
                    Button("Add Host Name", systemImage: "plus") { hosts.append(PairRow()) }.buttonStyle(.borderless)
                    Toggle("Remove the container when it stops", isOn: $run.remove)
                    TextField("More docker run options", text: $run.runOptions, prompt: Text(verbatim: "--cpus 2 --memory 1g")).font(.code())
                    if run.builds {
                        TextField("More docker build options", text: $run.buildOptions, prompt: Text(verbatim: "--no-cache")).font(.code())
                    }
                } header: {
                    Text("Run")
                } footer: {
                    Text("It runs in the Run panel: its output shows there and Stop stops the container. On AI Studio’s engine host.docker.internal is this Mac, its localhost services included.")
                }

                debugSection

                if let problem {
                    Text(verbatim: problem).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            HStack {
                if oldLabel != nil {
                    Button("Remove…", role: .destructive) { confirmingRemove = true }
                }
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save") { save(thenRun: false) }
                    .disabled(!valid || saving)
                Button("Save and Run") { save(thenRun: true) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid || saving)
            }
            .padding(12)
        }
        .frame(width: 640, height: 720)
        .onAppear(perform: load)
        .confirmationDialog("Remove “\(oldLabel ?? "")” from tasks.json?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) {
                Task {
                    do { try await runs.remove(oldLabel ?? ""); dismiss() } catch { problem = error.localizedDescription }
                }
            }
        }
    }

    /// The program under its language's debugger in the container, debugged from here. Rosetta can't stop a Go or
    /// .NET program, so amd64 ones are debugged on AI Studio's x86_64 engine, which QEMU emulates.
    @ViewBuilder private var debugSection: some View {
        Section {
            Toggle("Debug configuration", isOn: $debugs)
            if debugs {
                Picker("Language", selection: Binding(get: { language }, set: { new in
                    if Int(debugPort) == language.standardPort || debugPort.isEmpty { debugPort = String(new.standardPort) }
                    language = new
                    readDebuggerBuilds()
                })) {
                    Text("Go · Delve").tag(ContainerRun.Debug.Language.go)
                    Text("Python · debugpy").tag(ContainerRun.Debug.Language.python)
                    Text("Node.js · inspector").tag(ContainerRun.Debug.Language.node)
                    Text(".NET · netcoredbg").tag(ContainerRun.Debug.Language.dotnet)
                }
                HStack {
                    TextField(programTitle, text: $program, prompt: Text(verbatim: programPrompt)).font(.code())
                    if run.builds { Button("From the Dockerfile") { Task { await guessDebug() } } }
                }
                TextField("Debugger’s port", text: $debugPort, prompt: Text(verbatim: String(language.standardPort))).frame(maxWidth: 220)
                if language != .node {
                    LabeledContent("Debugger") {
                        HStack {
                            if debuggerBuilds.isEmpty {
                                Text(language == .go ? "Built at the first debug run" : "Downloaded at the first debug run").foregroundStyle(.secondary)
                            } else {
                                Text(verbatim: debuggerBuilds.joined(separator: ", ")).foregroundStyle(.secondary)
                                Button(language == .go ? "Rebuild" : "Download Again") {
                                    do {
                                        try ContainerRun.removeDebuggerBuilds(language)
                                        debuggerBuilds = []
                                    } catch {
                                        problem = error.localizedDescription
                                    }
                                }
                                .help("Removes the debugger kept in ~/.ai-studio: the next debug run gets the latest one")
                            }
                        }
                    }
                }
                ForEach($sources) { $row in
                    HStack(spacing: 8) {
                        TextField("On this Mac", text: $row.key, prompt: Text(verbatim: "${workspaceFolder}")).labelsHidden().font(.code())
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        TextField("In the image", text: $row.value, prompt: Text(verbatim: language == .node ? "/usr/src/app" : language == .python ? "/app" : "/src")).labelsHidden().font(.code())
                        remove { sources.removeAll { $0.id == row.id } }
                    }
                }
                if language != .node || sources.isEmpty {
                    Button("Add Source Folder", systemImage: "plus") { sources.append(PairRow()) }.buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Debug")
        } footer: {
            if debugs { Text(debugFooter) }
        }
        .onAppear(perform: readDebuggerBuilds)
    }

    private var programTitle: LocalizedStringKey {
        switch language {
        case .go: "Program inside"
        case .python: "Script or module inside"
        case .node: "Script inside"
        case .dotnet: "Assembly inside"
        }
    }

    private var programPrompt: String {
        switch language {
        case .go: "./server"
        case .python: "-m uvicorn app:app --host 0.0.0.0"
        case .node: "server.js"
        case .dotnet: "/app/Service.dll"
        }
    }

    private var debugFooter: String {
        let name = "“\(run.label.isEmpty ? "…" : run.label) (debug)”"
        if amd64ThroughRosetta && language.needsX86Machine {
            return String(localized: "\(language == .go ? "Delve" : "netcoredbg") can’t stop an amd64 program running through Rosetta, so \(name) builds and runs it on AI Studio’s x86_64 engine (QEMU) instead — many times slower, but its breakpoints stop. Set that engine up on the Containers page, under AI Studio’s Engine.")
        }
        switch language {
        case .go:
            return String(localized: "\(name) joins the Debug menu: the container starts under Delve, then the debugger attaches with your breakpoints. Sources map where the build copied them, so breakpoints set here land in the image. Built with -gcflags=all=\"-N -l\" its variables all show; optimized, some are optimized out.")
        case .python:
            return String(localized: "\(name) joins the Debug menu: the container runs the program under debugpy — mounted in, the image stays as it is — which waits for the debugger before the first line. The image needs python3; sources map where the image has them.")
        case .node:
            return String(localized: "\(name) joins the Debug menu: the container runs the script with Node’s inspector, stopped before its first line until the debugger attaches and lets it go on. Sources map where the image has them.")
        case .dotnet:
            let about = String(localized: "\(name) joins the Debug menu: the container starts netcoredbg — mounted in — and the debugger tells it to start the assembly. Sources map where the build had them, as its PDBs say; build in Debug for every variable. netcoredbg needs an image on glibc: not Alpine’s.")
            // AI Studio's engines start their kernel without SME, which is what trips .NET 9 (`LimaDockerEngine.hidesSME`).
            guard run.platform != "linux/amd64", engine != .intel, engine != .own, ContainerRun.Debug.Language.cpuHasSMEWithoutSVE else { return about }
            return about + " " + String(localized: "On this Mac’s processor an arm64 .NET 9 program ends as soon as the debugger stops it on an engine whose kernel has SME — .NET 9 reads an SVE register the processor hasn’t; .NET 8 and 10 don’t. Debug it on AI Studio’s engine, on .NET 8 or 10, or as amd64.")
        }
    }

    private func readDebuggerBuilds() {
        debuggerBuilds = ContainerRun.debuggerBuilds(language).map { "\($0.name) · \($0.made.formatted(date: .abbreviated, time: .omitted))" }
    }

    private func guessDebug() async {
        guard let text = await runs.read(expanded(run.dockerfile)) else {
            problem = String(localized: "Couldn’t read the Dockerfile at \(expanded(run.dockerfile)).")
            return
        }
        problem = nil
        let guess = ContainerRun.debugGuess(dockerfile: text, context: run.context)
        if guess.language != language {
            if Int(debugPort) == language.standardPort || debugPort.isEmpty { debugPort = String(guess.language.standardPort) }
            language = guess.language
            readDebuggerBuilds()
        }
        if !guess.program.isEmpty { program = guess.program }
        if !guess.sources.isEmpty { sources = guess.sources.map { PairRow(key: $0.local, value: $0.remote) } }
    }

    /// What it can start first: other containers and compose tasks of tasks.json, and compose files' services.
    private var candidates: [(label: String, title: String)] {
        let own = [oldLabel, run.label].compactMap(\.self)
        var list = runs.otherTasks.filter { !own.contains($0) }.map { (label: $0, title: $0) }
        for service in runs.composeServices where !list.contains(where: { $0.label == service.label }) {
            list.append((label: service.label, title: service.title))
        }
        return list
    }

    private var valid: Bool {
        !run.label.trimmingCharacters(in: .whitespaces).isEmpty && !run.image.trimmingCharacters(in: .whitespaces).isEmpty
            && ports.allSatisfy { Int($0.container) != nil && ($0.host.isEmpty || Int($0.host) != nil) }
    }

    // MARK: Rows

    private func remove(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
    }

    @ViewBuilder private func pairs(_ rows: Binding<[PairRow]>, key: String, value: String) -> some View {
        ForEach(rows) { $row in
            HStack(spacing: 8) {
                TextField("Name", text: $row.key, prompt: Text(verbatim: key)).labelsHidden().font(.code())
                Text(verbatim: rows.wrappedValue.first.map { _ in key == "KEY" ? "=" : "→" } ?? "=").foregroundStyle(.secondary)
                TextField("Value", text: $row.value, prompt: Text(verbatim: value)).labelsHidden().font(.code())
                remove { rows.wrappedValue.removeAll { $0.id == row.id } }
            }
        }
    }

    /// A path field with Choose… on this Mac; a chosen path inside the repository is written with ${workspaceFolder}.
    private func pathField(_ title: LocalizedStringKey, text: Binding<String>, folder: Bool) -> some View {
        LabeledContent(title) {
            HStack {
            TextField(title, text: text).labelsHidden().font(.code()).multilineTextAlignment(.trailing).truncationMode(.head)
            if runs.isLocal {
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = !folder
                    panel.canChooseDirectories = folder
                    panel.directoryURL = URL(fileURLWithPath: expanded(text.wrappedValue)).deletingLastPathComponent()
                    if panel.runModal() == .OK, let url = panel.url { text.wrappedValue = relative(url.path) }
                }
            }
            }
        }
    }

    private func expanded(_ path: String) -> String {
        let full = path.replacingOccurrences(of: "${workspaceFolder}", with: workspace)
        return full.hasPrefix("/") ? full : (workspace as NSString).appendingPathComponent(full)
    }

    private func relative(_ path: String) -> String {
        if path == workspace { return "${workspaceFolder}" }
        if path.hasPrefix(workspace + "/") { return "${workspaceFolder}" + path.dropFirst(workspace.count) }
        return path
    }

    // MARK: Loading and saving

    private func load() {
        run = original
        if oldLabel == nil {
            if run.dockerfile == "Dockerfile" { run.dockerfile = "${workspaceFolder}/Dockerfile" }
            if run.context == "." { run.context = "${workspaceFolder}" }
        }
        ports = run.ports.map { PortRow(host: $0.host.map(String.init) ?? "", container: String($0.container), udp: $0.udp) }
        environment = run.environment.sorted { $0.key < $1.key }.map { PairRow(key: $0.key, value: $0.value) }
        volumes = run.volumes.map { VolumeRow(local: $0.local, container: $0.container, readOnly: $0.readOnly) }
        hosts = run.extraHosts.map { PairRow(key: $0.name, value: $0.ip) }
        engine = run.dockerHost.isEmpty ? .terminal : run.dockerHost == Self.ownEngine ? .own : run.dockerHost == Self.intelEngine ? .intel : .other
        if let debug = run.debug {
            debugs = true
            language = debug.language
            program = debug.program
            debugPort = String(debug.port)
            sources = debug.sources.map { PairRow(key: $0.local, value: $0.remote) }
        }
    }

    private func exposed() async {
        guard let text = await runs.read(expanded(run.dockerfile)) else {
            problem = String(localized: "Couldn’t read the Dockerfile at \(expanded(run.dockerfile)).")
            return
        }
        problem = nil
        let found = ContainerRun.exposedPorts(inDockerfile: text)
        for port in found where !ports.contains(where: { $0.container == String(port.container) }) {
            ports.append(PortRow(host: String(port.container), container: String(port.container), udp: port.udp))
        }
    }

    private func save(thenRun: Bool) {
        var edited = run
        edited.label = run.label.trimmingCharacters(in: .whitespaces)
        edited.image = run.image.trimmingCharacters(in: .whitespaces)
        edited.ports = ports.compactMap { row in Int(row.container).map { ContainerRun.Port(host: Int(row.host), container: $0, udp: row.udp) } }
        edited.environment = Dictionary(environment.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { ($0.key.trimmingCharacters(in: .whitespaces), $0.value) }, uniquingKeysWith: { _, new in new })
        edited.volumes = volumes.filter { !$0.local.isEmpty && !$0.container.isEmpty }.map { ContainerRun.Volume(local: $0.local, container: $0.container, readOnly: $0.readOnly) }
        edited.extraHosts = hosts.filter { !$0.key.isEmpty && !$0.value.isEmpty }.map { ContainerRun.Host(name: $0.key, ip: $0.value) }
        edited.debug = debugs && !program.trimmingCharacters(in: .whitespaces).isEmpty
            ? ContainerRun.Debug(language: language, program: program.trimmingCharacters(in: .whitespaces),
                                 sources: sources.filter { !$0.key.isEmpty && !$0.value.isEmpty }.map { .init(local: $0.key, remote: $0.value) },
                                 port: Int(debugPort) ?? language.standardPort,
                                 dockerHost: amd64ThroughRosetta && language.needsX86Machine ? Self.intelEngine : "")
            : nil
        switch engine {
        case .terminal: edited.dockerHost = ""
        case .own: edited.dockerHost = Self.ownEngine
        case .intel: edited.dockerHost = Self.intelEngine
        case .other: break
        }
        saving = true
        problem = nil
        Task {
            do {
                try await runs.save(edited, replacing: oldLabel)
                if thenRun, let configuration = runs.configurations.first(where: { $0.source == .vscode && $0.name == edited.label }) {
                    runs.run(configuration)
                }
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            saving = false
        }
    }
}
