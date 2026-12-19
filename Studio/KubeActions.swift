import AppKit
import Databases
import Kube
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Port forwards

/// A pod's port on this Mac.
struct KubeForward: Identifiable {
    let id = UUID()
    let forward: KubePortForward
    let context: String
    var address: String { "127.0.0.1:\(forward.localPort)" }
}

struct KubeForwardRow: View {
    let item: KubeForward
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.left.arrow.right").foregroundStyle(StudioColor.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.address).font(.code())
                Text(verbatim: "\(item.forward.pod):\(item.forward.remotePort) · \(item.context)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.address, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .help("Copy the address")
            .accessibilityLabel("Copy the address")
            Button {
                if let url = URL(string: "http://\(item.address)") { NSWorkspace.shared.open(url) }
            } label: {
                Image(systemName: "safari")
            }
            .help("Open in the browser")
            .accessibilityLabel("Open in the browser")
            Button(action: stop) {
                Image(systemName: "stop.circle")
            }
            .help("Stop forwarding")
            .accessibilityLabel("Stop forwarding")
        }
        .buttonStyle(.borderless)
    }
}

/// Which port of a pod or a service, and where on this Mac. A service's port goes to one of its running pods, as
/// `kubectl port-forward service/…` does.
struct KubeForwardSheet: View {
    struct Port: Hashable, Identifiable {
        let name: String?
        let port: Int
        /// A service's target: a number, or the name of a container's port.
        let target: String?
        var id: String { "\(name ?? "")\(port)" }
    }

    let row: KubeRow
    let kind: KubeKind
    let client: KubeClient
    let cluster: KubeCluster
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Port?
    @State private var typed = ""
    @State private var local = ""
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Forward a Port").font(.title3.bold())
            Group {
                if kind == .services { Text("Service \(row.name) in \(cluster.context.name)") } else { Text("Pod \(row.name) in \(cluster.context.name)") }
            }
            .foregroundStyle(.secondary)
            if !ports.isEmpty {
                Picker("Port", selection: $picked) {
                    ForEach(ports) { port in
                        Text(verbatim: port.name.map { "\(port.port) (\($0))" } ?? "\(port.port)").tag(Optional(port))
                    }
                    Text("Another…").tag(Port?.none)
                }
            }
            if picked == nil {
                TextField("Port in the pod", text: $typed, prompt: Text(verbatim: "8080"))
            }
            TextField("Port on this Mac", text: $local, prompt: Text("Any free one"))
            Text("Connections to 127.0.0.1 on this Mac go to the pod, until you stop it or AI Studio quits. Kubernetes counts it as an action on the pod.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Forward") { Task { await forward() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || remotePort == nil)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 440)
        .onAppear {
            picked = ports.first
            if let port = ports.first?.port, port >= 1024 { local = String(port) }
        }
        .onChange(of: picked) { _, port in
            if let port = port?.port, port >= 1024 { local = String(port) } else { local = "" }
        }
    }

    private var ports: [Port] {
        if kind == .services {
            return (row.object.at("spec", "ports")?.items ?? []).compactMap { port in
                port["port"]?.int.map { Port(name: port["name"]?.string, port: $0, target: port["targetPort"]?.string) }
            }
        }
        return (row.object.at("spec", "containers")?.items ?? []).flatMap { container in
            (container["ports"]?.items ?? []).compactMap { port in port["containerPort"]?.int.map { Port(name: port["name"]?.string, port: $0, target: nil) } }
        }
    }

    private var remotePort: Int? { picked?.port ?? Int(typed.trimmingCharacters(in: .whitespaces)) }

    private func forward() async {
        guard let remotePort else { return }
        working = true
        defer { working = false }
        do {
            var pod = row.name
            var port = remotePort
            let namespace = row.namespace ?? ""
            if kind == .services {
                (pod, port) = try await Self.podOfService(row, port: picked, typed: remotePort, client: client)
            }
            try await cluster.forward(pod: pod, namespace: namespace, port: port, localPort: UInt16(local) ?? 0)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A running pod the service sends to, and the pod's port for the service's.
    static func podOfService(_ service: KubeRow, port: Port?, typed: Int, client: KubeClient) async throws -> (String, Int) {
        let selector = (service.object.at("spec", "selector")?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }.joined(separator: ",")
        guard !selector.isEmpty else { throw KubeClient.Failure(message: String(localized: "The service selects no pods."), status: nil) }
        let pods = KubeKind.pods.rows(of: try await client.get(KubeKind.pods.path(namespace: service.namespace), query: ["labelSelector": selector]))
        guard let pod = pods.first(where: { $0.tone == .ok }) ?? pods.first else {
            throw KubeClient.Failure(message: String(localized: "No pod of the service is running."), status: nil)
        }
        guard let port else { return (pod.name, typed) }
        if let target = port.target, let number = Int(target) { return (pod.name, number) }
        if let target = port.target {
            let named = (pod.object.at("spec", "containers")?.items ?? []).flatMap { $0["ports"]?.items ?? [] }
                .first { $0["name"]?.string == target }?["containerPort"]?.int
            if let named { return (pod.name, named) }
        }
        return (pod.name, port.port)
    }
}

// MARK: Shells

/// A shell in a pod — in one of its containers, or in a debug container added beside one.
@MainActor
@Observable
final class KubeShell {
    let session: StreamTerminalSession
    let container: String
    let isDebug: Bool
    @ObservationIgnored private var stream: KubeStream?
    @ObservationIgnored private var pump: Task<Void, Never>?

    private init(session: StreamTerminalSession, container: String, isDebug: Bool) {
        self.session = session
        self.container = container
        self.isDebug = isDebug
    }

    /// Bash where the image has it, sh otherwise; or, with `debugImage`, a debug container's shell.
    static func open(client: KubeClient, pod: String, namespace: String, container: String, debugImage: String?) async throws -> KubeShell {
        let stream: KubeStream
        var name = container
        if let debugImage {
            name = try await client.addDebugContainer(pod: pod, namespace: namespace, target: container, image: debugImage)
            stream = try await client.attach(pod: pod, namespace: namespace, container: name)
        } else {
            stream = try await client.exec(pod: pod, namespace: namespace, container: container,
                                           command: ["sh", "-c", "command -v bash >/dev/null 2>&1 && exec bash -l || exec sh -l"])
        }
        let session = StreamTerminalSession(name: "\(pod)/\(name)", write: { data in try? await stream.send(data) },
                                            resize: { columns, rows in await stream.resize(columns: columns, rows: rows) })
        let shell = KubeShell(session: session, container: name, isDebug: debugImage != nil)
        shell.stream = stream
        if debugImage != nil {
            session.receive(Data((String(localized: "A debug container beside \(container), sharing its processes. Press Return for a prompt.") + "\r\n").utf8))
        }
        shell.pump = Task { [weak shell] in
            do {
                for try await message in stream.messages {
                    switch message.channel {
                    case 1, 2: shell?.session.receive(message.data)
                    case 3:
                        let status = JSONNode.parse(String(decoding: message.data, as: UTF8.self))
                        shell?.session.end(status?["status"]?.string == "Success" ? String(localized: "The shell ended.") : status?["message"]?.string ?? String(localized: "The shell ended."))
                    default: break
                    }
                }
                shell?.session.end(String(localized: "The shell ended."))
            } catch {
                shell?.session.end(error.localizedDescription)
            }
        }
        return shell
    }

    func close() {
        pump?.cancel()
        let stream = stream
        Task { await stream?.close() }
        session.end(String(localized: "Closed."))
    }

    /// A shell nobody holds any more — its list or cluster was let go — ends in the pod too.
    isolated deinit {
        pump?.cancel()
        let stream = stream
        Task { await stream?.close() }
    }
}

/// The pod's shell, or what opens one: a container's shell, or a debug container beside it.
struct KubeShellView: View {
    @Bindable var state: KubeListState
    let row: KubeRow
    let client: KubeClient
    @State private var container = ""
    @State private var image = "busybox:1.37"
    @State private var asks: Bool?
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        if let shell = state.shells[row.id] {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: shell.isDebug ? "ladybug" : "terminal").foregroundStyle(.secondary)
                    Text(verbatim: shell.container).font(.code(-2))
                    if shell.session.ended != nil { Text("ended").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button(shell.session.ended == nil ? "Close" : "Clear") {
                        shell.close()
                        state.shells[row.id] = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                StreamTerminalPane(session: shell.session)
                    .padding(.leading, 6)
            }
        } else {
            starter
        }
    }

    private var containers: [String] {
        (row.object.at("spec", "containers")?.items ?? []).compactMap { $0["name"]?.string }
    }

    private var starter: some View {
        Form {
            Picker("Container", selection: $container) {
                ForEach(containers, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            Section {
                Button("Open a Shell…") { asks = false }
                    .disabled(working || container.isEmpty)
            } footer: {
                Text("Bash or sh inside the container, as kubectl exec -it runs it.").foregroundStyle(.secondary)
            }
            Section {
                TextField("Debug image", text: $image)
                Button("Add a Debug Container…") { asks = true }
                    .disabled(working || container.isEmpty || image.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("For an image without a shell or tools: a container from this image joins the pod beside the one chosen, sees its processes, and opens a shell — kubectl debug. It stays in the pod's description, ended, until the pod is replaced.")
                    .foregroundStyle(.secondary)
            }
            if working { ProgressView().controlSize(.small) }
            if let problem { Text(verbatim: problem).foregroundStyle(StudioColor.failure) }
        }
        .formStyle(.grouped)
        .onAppear {
            if container.isEmpty { container = containers.first ?? "" }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioKubeShell") { Task { await open(debug: false) } }
            #endif
        }
        .confirmationDialog(asks == true ? "Add a debug container to \(row.name)?" : "Open a shell in \(row.name)?",
                            isPresented: Binding(get: { asks != nil }, set: { if !$0 { asks = nil } })) {
            Button(asks == true ? "Add and Open" : "Open") {
                let debug = asks == true
                asks = nil
                Task { await open(debug: debug) }
            }
        } message: {
            Text(asks == true ? "The pod gets a container from \(image) beside \(container). It can't be taken out of the pod again." : "Commands you type run in \(container) as its user.")
        }
    }

    private func open(debug: Bool) async {
        working = true
        problem = nil
        defer { working = false }
        do {
            state.shells[row.id] = try await KubeShell.open(client: client, pod: row.name, namespace: row.namespace ?? "", container: container,
                                                           debugImage: debug ? image.trimmingCharacters(in: .whitespaces) : nil)
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// A stream terminal's view in SwiftUI; it takes the keyboard when shown.
struct StreamTerminalPane: NSViewRepresentable {
    let session: StreamTerminalSession

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        place(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if container.subviews.first !== session.view { place(in: container) }
    }

    private func place(in container: NSView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        let view = session.view
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
}

/// Scale, restart and delete; each asks first. A cluster whose server is read only (without `READ_ONLY_MODE=false`)
/// shows them unavailable, with the way to allow them.
struct KubeChangeMenu: View {
    enum Asked: Identifiable {
        case restart, delete
        var id: Self { self }
    }

    let row: KubeRow
    let kind: KubeKind
    let client: KubeClient
    /// Whether the project's server for the cluster allows changes.
    let allowed: Bool
    let cluster: String
    let editProject: () -> Void
    /// Reads the list again once the cluster took the change.
    let changed: () async -> Void
    @State private var asked: Asked?
    @State private var scaling = false
    @State private var problem: String?

    var body: some View {
        Menu {
            Group {
                if kind.scales { Button("Scale…") { scaling = true } }
                if kind.restarts { Button("Restart…") { asked = .restart } }
                if kind.scales || kind.restarts { Divider() }
                Button("Delete…", role: .destructive) { asked = .delete }
            }
            .disabled(!allowed)
            if !allowed {
                Divider()
                Section("\(cluster) is read only in this project") {
                    Button("Allow Changes in the Project’s Settings…", action: editProject)
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change…")
        .accessibilityLabel("Change…")
        .confirmationDialog(asked == .delete ? "Delete \(row.name)?" : "Restart \(row.name)?",
                            isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { asked in
            Button(asked == .delete ? "Delete" : "Restart", role: asked == .delete ? .destructive : nil) {
                Task { await run(asked) }
            }
        } message: { asked in
            if asked == .delete && kind == .pods {
                Text("Its owner, if it has one, starts another in its place; a pod nobody owns is gone.")
            } else if asked == .delete {
                Text("\(String(localized: String.LocalizationValue(kind.title))) \(row.name) is deleted from the cluster, with what it owns.")
            } else {
                Text("Its pods are replaced one by one, as kubectl rollout restart does.")
            }
        }
        .sheet(isPresented: $scaling) {
            KubeScaleSheet(row: row, kind: kind, client: client, changed: changed)
        }
        .alert("The cluster refused", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: problem ?? "")
        }
    }

    private func run(_ asked: Asked) async {
        do {
            switch asked {
            case .restart: try await client.restart(kind, name: row.name, namespace: row.namespace ?? "")
            case .delete: try await client.delete(kind, name: row.name, namespace: row.namespace)
            }
            await changed()
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// How many pods a Deployment or StatefulSet keeps, as `kubectl scale` sets it.
private struct KubeScaleSheet: View {
    let row: KubeRow
    let kind: KubeKind
    let client: KubeClient
    let changed: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var replicas = 1
    @State private var working = false
    @State private var problem: String?

    private var current: Int { row.object.at("spec", "replicas")?.int ?? 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scale \(row.name)").font(.title3.bold())
            Text("Now \(current) wanted, \(row.object.at("status", "readyReplicas")?.int ?? 0) ready.").foregroundStyle(.secondary)
            Stepper(value: $replicas, in: 0...100) {
                Text("Replicas: \(replicas)").monospacedDigit()
            }
            if replicas == 0 {
                Text("With 0 every pod stops; it serves nothing until scaled up again.")
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
            }
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Scale") { Task { await scale() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || replicas == current)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { replicas = current }
    }

    private func scale() async {
        working = true
        defer { working = false }
        do {
            try await client.scale(kind, name: row.name, namespace: row.namespace ?? "", replicas: replicas)
            await changed()
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
