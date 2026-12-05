import Containers
import Environments
import SwiftUI
import Terminals

/// Containers: what runs in AI Studio's Docker Engine — containers grouped by their compose project, with their
/// state, ports, logs and a shell inside — and its images and volumes.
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
    @State private var containers: [DockerContainer] = []
    @State private var images: [DockerImage] = []
    @State private var volumes: [DockerVolume] = []
    @State private var problem: String?
    @State private var busy: Set<String> = []
    @State private var logs: DockerContainer?
    @State private var shell: TerminalSession?
    @State private var removing: DockerContainer?
    @Environment(\.openSettings) private var openSettings

    private var api: DockerAPI { DockerAPI(socket: service.engine.socket) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if service.state == .running {
                content
            } else {
                stopped
            }
        }
        .navigationTitle("Containers")
        .task {
            while !Task.isCancelled {
                await service.refresh()
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(item: $logs) { container in
            ContainerLogs(container: container, api: api) { logs = nil }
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
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let container = removing { act(on: container.id) { try await api.removeContainer(container.id) } }
            }
        } message: {
            Text("The container stops and is deleted; its volumes stay.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Circle().fill(service.state == .running ? Color.green : Color.secondary).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Docker Engine").font(.headline)
                Text(engineLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if service.state == .running {
                Picker("Show", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Button {
                SettingsPage.docker.open(with: openSettings)
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Docker settings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var engineLine: String {
        if let activity = service.activity { return activity }
        switch service.state {
        case .running:
            let running = containers.filter(\.isRunning).count
            return String(localized: "Running · \(running) of \(containers.count) containers up")
        case .stopped: return String(localized: "Stopped")
        case .notCreated: return String(localized: "Not set up")
        case .notInstalled: return String(localized: "Lima isn’t installed")
        case .failed(let message): return message
        }
    }

    private var stopped: some View {
        VStack(spacing: 12) {
            Image(systemName: "shippingbox").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(service.state == .notCreated || service.state == .notInstalled ? "The Docker Engine isn’t set up yet." : "The Docker Engine is stopped.")
                .font(.title3)
            if service.activity != nil {
                ProgressView().controlSize(.small)
                Text(verbatim: service.log.last ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Button(service.state == .notCreated || service.state == .notInstalled ? "Set Up" : "Start") { Task { await service.start() } }
                    .buttonStyle(.borderedProminent)
            }
            if let problem = service.problem {
                Text(verbatim: problem).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        List {
            if let problem {
                Text(verbatim: problem).foregroundStyle(.red)
            }
            switch kind {
            case .containers:
                if containers.isEmpty {
                    Text("No containers. Start some with docker run or docker compose up.").foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.name) { group in
                    Section {
                        ForEach(group.containers) { container in row(container) }
                    } header: {
                        HStack {
                            Text(verbatim: group.name)
                            Spacer()
                            Text(verbatim: "\(group.containers.filter(\.isRunning).count)/\(group.containers.count)").foregroundStyle(.secondary)
                        }
                    }
                }
            case .images:
                ForEach(images) { image in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: image.tags.first ?? String(image.id.dropFirst(7).prefix(12)))
                            if image.tags.count > 1 {
                                Text(verbatim: image.tags.dropFirst().joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(image.created, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: image.size, countStyle: .file))
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                        Button { act(on: image.id) { try await api.removeImage(image.id) } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Remove image")
                    }
                }
            case .volumes:
                ForEach(volumes) { volume in
                    HStack {
                        Text(verbatim: volume.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let project = volume.project { Text(verbatim: project).font(.caption).foregroundStyle(.secondary) }
                        Button { act(on: volume.name) { try await api.removeVolume(volume.name) } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Remove volume")
                    }
                }
            }
        }
    }

    /// Containers by compose project, the others last.
    private var groups: [(name: String, containers: [DockerContainer])] {
        let byProject = Dictionary(grouping: containers) { $0.project ?? "" }
        let named = byProject.keys.filter { !$0.isEmpty }.sorted().map { ($0, byProject[$0]!.sorted { $0.name < $1.name }) }
        let others = byProject[""].map { [(String(localized: "Other containers"), $0.sorted { $0.name < $1.name })] } ?? []
        return named + others
    }

    private func row(_ container: DockerContainer) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color(container.state)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: container.service ?? container.name).fontWeight(.medium)
                Text(verbatim: container.image + " · " + container.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            ForEach(container.ports.prefix(3), id: \.self) { port in
                if let published = port.split(separator: "→").first, port.contains("→") {
                    Link(port, destination: URL(string: "http://localhost:\(published)")!).font(.caption.monospaced())
                } else {
                    Text(verbatim: port).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            if busy.contains(container.id) {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 2) {
                    if container.isRunning {
                        Button { act(on: container.id) { try await api.stop(container.id) } } label: { Image(systemName: "stop.fill") }.help("Stop")
                        Button { act(on: container.id) { try await api.restart(container.id) } } label: { Image(systemName: "arrow.clockwise") }.help("Restart")
                        if let docker = DockerCommand.executable {
                            Button { openShell(container, docker: docker) } label: { Image(systemName: "terminal") }.help("Shell inside")
                        }
                    } else {
                        Button { act(on: container.id) { try await api.start(container.id) } } label: { Image(systemName: "play.fill") }.help("Start")
                    }
                    Button { logs = container } label: { Image(systemName: "text.alignleft") }.help("Logs")
                    Button { removing = container } label: { Image(systemName: "trash") }.help("Remove")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(container.id, forType: .string)
            }
        }
    }

    private func color(_ state: String) -> Color {
        switch state {
        case "running": .green
        case "paused", "restarting": .orange
        case "dead": .red
        default: .secondary
        }
    }

    private func load() async {
        guard service.state == .running else { return }
        do {
            switch kind {
            case .containers: containers = try await api.containers()
            case .images:
                images = try await api.images().sorted { $0.created > $1.created }
                containers = try await api.containers()
            case .volumes: volumes = try await api.volumes().sorted { $0.name < $1.name }
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func act(on id: String, _ work: @escaping () async throws -> Void) {
        busy.insert(id)
        Task {
            do {
                try await work()
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
            busy.remove(id)
            await load()
        }
    }

    private func openShell(_ container: DockerContainer, docker: URL) {
        let launch = ProcessLaunch(executable: docker.path(percentEncoded: false), arguments: [
            "-H", "unix://" + service.engine.socket.path(percentEncoded: false), "exec", "-it", container.id,
            "sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi",
        ])
        shell = TerminalSession(name: container.name, launch: launch)
    }
}

/// A container's last lines of output, read again on request.
private struct ContainerLogs: View {
    let container: DockerContainer
    let api: DockerAPI
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: container.name).font(.headline)
                Spacer()
                Button("Reload") { Task { await load() } }
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(verbatim: problem ?? (text.isEmpty ? String(localized: "No output.") : text))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: text) { proxy.scrollTo("end") }
            }
        }
        .frame(width: 820, height: 520)
        .task { await load() }
    }

    private func load() async {
        do {
            text = try await api.logs(container.id)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
