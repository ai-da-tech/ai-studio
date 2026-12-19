import Containers
import StudioArt
import SwiftUI

/// A port row being edited: the port on this Mac as typed (empty: not published), the one inside, tcp or udp.
private struct PortRow: Identifiable, Hashable {
    let id = UUID()
    var host = ""
    var container = ""
    var kind = "tcp"

    init(host: String = "", container: String = "", kind: String = "tcp") {
        self.host = host
        self.container = container
        self.kind = kind
    }

    init(_ port: DockerPort) {
        self.init(host: port.host.map(String.init) ?? "", container: String(port.container), kind: port.kind)
    }

    var port: DockerPort? {
        guard let inside = Int(container.trimmingCharacters(in: .whitespaces)), (1...65535).contains(inside) else { return nil }
        let outside = Int(host.trimmingCharacters(in: .whitespaces))
        return DockerPort(host: outside.flatMap { (1...65535).contains($0) ? $0 : nil }, container: inside, kind: kind)
    }
}

/// The rows of ports, with a header and an Add button: shared by the two sheets.
private struct PortsEditor: View {
    @Binding var rows: [PortRow]

    var body: some View {
        Section {
            if rows.isEmpty {
                Text("No ports.").foregroundStyle(.secondary)
            }
            ForEach($rows) { $row in
                HStack(spacing: 8) {
                    TextField("On this Mac", text: $row.host, prompt: Text("Not published"))
                        .labelsHidden()
                        .frame(width: 120)
                        .font(.code())
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Inside", text: $row.container, prompt: Text("Port"))
                        .labelsHidden()
                        .frame(width: 80)
                        .font(.code())
                    Picker("Protocol", selection: $row.kind) {
                        Text(verbatim: "tcp").tag("tcp")
                        Text(verbatim: "udp").tag("udp")
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    if let port = row.port?.host {
                        Link("localhost:\(String(port))", destination: URL(string: "http://localhost:\(port)")!).font(.caption)
                    }
                    Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove the port")
                }
            }
            Button("Add Port", systemImage: "plus") { rows.append(PortRow()) }
                .buttonStyle(.borderless)
        } header: {
            Text("Ports · this Mac → inside")
        } footer: {
            Text("A published port opens on localhost; with Colima, it reaches the Mac by itself. An empty port on this Mac leaves it open only to other containers.")
        }
    }
}

/// A container's ports, published on this Mac: Docker can't change them on a container, so it is made again
/// with the same settings, as one would with `docker run` by hand (the user, 2026-12-11).
struct ContainerPortsSheet: View {
    let container: DockerContainer
    let api: DockerAPI
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PortRow] = []
    @State private var loaded = false
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Container") { Text(verbatim: container.name) }
                    LabeledContent("Image") { Text(verbatim: container.image).foregroundStyle(.secondary) }
                }
                if loaded {
                    PortsEditor(rows: $rows)
                } else {
                    ProgressView().controlSize(.small)
                }
                Section {
                    Text("Saving makes the container again with the same image, settings, volumes and networks, and these ports; it restarts. Files it wrote outside its volumes are lost.")
                        .foregroundStyle(.secondary)
                    if let project = container.project {
                        Text("It belongs to the compose project \(project): put the ports in its compose file too, or the next docker compose up makes it again without them.")
                            .foregroundStyle(StudioColor.waiting)
                    }
                    if let problem {
                        Text(verbatim: problem).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save and Restart") { save() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!loaded || saving || rows.contains { $0.port == nil })
            }
            .padding(12)
        }
        .frame(width: 560, height: 520)
        .task {
            do {
                rows = try await api.ports(of: container.id).map(PortRow.init)
            } catch {
                problem = error.localizedDescription
            }
            loaded = true
        }
    }

    private func save() {
        saving = true
        problem = nil
        Task {
            do {
                try await api.publish(container.id, ports: rows.compactMap(\.port))
                done()
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            saving = false
        }
    }
}

/// A new container from an image, as `docker run -d`: its name, ports, variables and volumes.
struct RunContainerSheet: View {
    let image: DockerImage
    let api: DockerAPI
    /// The engine's volumes, to pick from.
    let volumes: [String]
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var rows: [PortRow] = []
    @State private var environment: [EnvRow] = []
    @State private var mounts: [MountRow] = []
    @State private var restart = false
    /// The image's own CPU, and the one to run it as.
    @State private var built: String?
    @State private var architecture = ""
    @State private var starting = false
    @State private var problem: String?

    fileprivate struct EnvRow: Identifiable { let id = UUID(); var key = ""; var value = "" }
    fileprivate struct MountRow: Identifiable { let id = UUID(); var source = ""; var target = "" }

    private var imageName: String { image.tags.first ?? image.id }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Image") { Text(verbatim: imageName).font(.code()) }
                    TextField("Name", text: $name, prompt: Text("Docker picks one"))
                    Toggle("Start again with the engine", isOn: $restart)
                        .help("Restart policy unless-stopped")
                    Picker("Architecture", selection: $architecture) {
                        Text("arm64 — this Mac’s").tag("arm64")
                        Text("amd64 — Intel, through Rosetta").tag("amd64")
                    }
                } footer: {
                    if !architecture.isEmpty, let built, built != architecture {
                        Text("This image is built for \(built): its \(architecture) build is pulled first, and the tag names that one afterwards.")
                    }
                }
                PortsEditor(rows: $rows)
                Section {
                    ForEach($environment) { $row in
                        HStack(spacing: 8) {
                            TextField("Name", text: $row.key, prompt: Text(verbatim: "KEY")).labelsHidden().font(.code())
                            Text(verbatim: "=").foregroundStyle(.secondary)
                            TextField("Value", text: $row.value, prompt: Text("value")).labelsHidden().font(.code())
                            Button { environment.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Variable", systemImage: "plus") { environment.append(EnvRow()) }.buttonStyle(.borderless)
                } header: {
                    Text("Environment")
                }
                Section {
                    ForEach($mounts) { $row in
                        HStack(spacing: 8) {
                            TextField("Volume or folder", text: $row.source, prompt: Text("Volume name or /path on this Mac")).labelsHidden().font(.code())
                            if !volumes.isEmpty {
                                Menu {
                                    ForEach(volumes, id: \.self) { volume in Button(volume) { row.source = volume } }
                                } label: { Image(systemName: "externaldrive") }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("Pick a volume")
                            }
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("Inside", text: $row.target, prompt: Text(verbatim: "/data")).labelsHidden().font(.code())
                            Button { mounts.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Volume", systemImage: "plus") { mounts.append(MountRow()) }.buttonStyle(.borderless)
                } header: {
                    Text("Volumes")
                } footer: {
                    Text("A name that isn't a volume yet makes one.")
                }
                if let problem {
                    Text(verbatim: problem).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            HStack {
                if starting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Run") { run() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(starting || rows.contains { $0.port == nil })
            }
            .padding(12)
        }
        .frame(width: 600, height: 620)
        .task {
            built = try? await api.architecture(ofImage: image.id)
            architecture = built == "amd64" ? "amd64" : "arm64"
            // The ports the image listens on, offered on the same number here.
            let exposed = (try? await api.exposedPorts(ofImage: image.id)) ?? []
            rows = exposed.map { PortRow(host: String($0.container), container: String($0.container), kind: $0.kind) }
        }
    }

    private func run() {
        var run = DockerRun(image: imageName)
        run.name = name
        run.ports = rows.compactMap(\.port)
        run.environment = environment.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }.map { "\($0.key.trimmingCharacters(in: .whitespaces))=\($0.value)" }
        run.mounts = mounts.filter { !$0.source.isEmpty && !$0.target.isEmpty }.map { ($0.source.trimmingCharacters(in: .whitespaces), $0.target.trimmingCharacters(in: .whitespaces)) }
        run.restartUnlessStopped = restart
        let other = !architecture.isEmpty && architecture != (built ?? "arm64")
        if !architecture.isEmpty { run.platform = "linux/\(architecture)" }
        starting = true
        problem = nil
        Task {
            do {
                if other {
                    // A local image is one CPU's build: the other one comes from the registry, by its tag.
                    guard let tag = image.tags.first else {
                        throw EngineError(String(localized: "This image has no name to pull its \(architecture) build by."))
                    }
                    try await api.pull(tag, platform: run.platform)
                }
                try await api.run(run)
                done()
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            starting = false
        }
    }
}
