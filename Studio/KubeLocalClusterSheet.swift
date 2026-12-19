import Containers
import Kube
import StudioArt
import SwiftUI

/// Create a Local Cluster, as the kuberneties extension has it: kind, k3d or minikube on a Docker Engine of this
/// Mac's, with its name, nodes, Kubernetes version and ports 80 and 443; the program is downloaded when the Mac
/// hasn't got it. The new cluster's context joins the kubeconfig as an imported one does. Below, the clusters the
/// programs already know, each deleted on a second confirmation.
struct KubeLocalClusterSheet: View {
    /// The kubeconfig the new context joins and the deleted one leaves.
    let kubeconfig: URL
    /// Contexts the kubeconfig has: a new cluster's must be another.
    let taken: Set<String>
    /// What joined the kubeconfig; nil when nothing did.
    let added: (KubeConfigImport.Outcome) -> Void
    /// A cluster deleted, by its context.
    let deleted: (String) -> Void
    let close: () -> Void

    @State private var engine = KubeLocalClusters.Engine.k3d
    @State private var name = "dev"
    @State private var workers = 0
    @State private var version = ""
    @State private var ingressPorts = false
    @State private var engines: [DockerEndpoint] = []
    @State private var answering: Set<String> = []
    @State private var docker: String?
    @State private var lookingForEngines = true
    @State private var downloading = false
    /// Bumped after a download, so the program is looked for again.
    @State private var installs = 0
    @State private var log: [String] = []
    @State private var working: Task<Void, Never>?
    @State private var problem: String?
    @State private var existing: [KubeLocalClusters.Cluster] = []
    @State private var listing = false
    @State private var deleting: KubeLocalClusters.Cluster?
    @State private var removing: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Engine", selection: $engine) {
                        ForEach(KubeLocalClusters.Engine.allCases) { Text(verbatim: $0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(verbatim: engine.detail).font(.callout).foregroundStyle(.secondary)
                    program
                } header: {
                    Text("Create a Local Cluster").font(.headline)
                }
                Section {
                    dockerPicker
                    TextField("Name", text: $name, prompt: Text(verbatim: "dev"))
                    LabeledContent("Context") { Text(verbatim: engine.context(name.trimmingCharacters(in: .whitespaces))).foregroundStyle(.secondary) }
                    Picker("Nodes", selection: $workers) {
                        Text("Single node").tag(0)
                        Text("1 control plane + 2 workers").tag(2)
                        Text("1 control plane + 3 workers").tag(3)
                    }
                    TextField("Kubernetes Version", text: $version, prompt: Text("The program’s default, or v1.31.0"))
                    Toggle("Map ports 80 and 443 of this Mac to the cluster", isOn: $ingressPorts)
                } footer: {
                    Text("With the ports mapped, an ingress controller in the cluster answers at http://localhost.")
                }
                .disabled(working != nil)
                if working != nil || !log.isEmpty {
                    Section("Progress") { progress }
                }
                clusters
            }
            .formStyle(.grouped)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 600, height: 640)
        .task { await findEngines() }
        .task(id: "\(docker ?? "")/\(installs)") { await listClusters() }
        .confirmationDialog(Text("Delete \(deleting?.engine.title ?? "") cluster “\(deleting?.name ?? "")” and everything in it?"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { cluster in
            Button("Delete", role: .destructive) { delete(cluster) }
        } message: { cluster in
            Text("Its context \(cluster.context) leaves the kubeconfig too; a copy of the file is kept first.")
        }
    }

    // MARK: Parts

    /// The program: found, or a button fetching it.
    @ViewBuilder private var program: some View {
        let _ = installs
        if let found = engine.program() {
            LabeledContent(engine.title) {
                Text(verbatim: found.path(percentEncoded: false)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        } else {
            HStack {
                Text("\(engine.title) isn’t on this Mac.").foregroundStyle(.secondary)
                Spacer()
                if downloading { ProgressView().controlSize(.small) }
                Button("Download (\(engine.approximateMegabytes) MB)") { download() }
                    .disabled(downloading)
            }
            .help("From \(engine.release.repository)’s releases on GitHub, checked against its SHA-256, into AI Studio’s folder")
        }
        if engine.needsDockerCommand, DockerCommand.executable == nil {
            Label("\(engine.title) needs the docker command: brew install docker. k3d doesn’t.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout)
        }
    }

    @ViewBuilder private var dockerPicker: some View {
        Picker("Docker Engine", selection: Binding(get: { docker ?? "" }, set: { docker = $0 })) {
            if lookingForEngines && engines.isEmpty { Text("Looking…").tag("") }
            ForEach(engines) { endpoint in
                Text(answering.contains(endpoint.id) ? LocalizedStringKey(endpoint.name) : "\(endpoint.name) (not running)").tag(endpoint.id)
            }
        }
        if let docker, let chosen = engines.first(where: { $0.id == docker }) {
            if chosen.isStudio, !answering.contains(docker) {
                Text(chosen.isIntel ? "AI Studio’s x86_64 engine isn’t running: start it on the Containers page, under AI Studio’s Engine."
                                    : "AI Studio’s Docker Engine isn’t running: start it on the Containers page.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if chosen.isIntel {
                Text("The x86_64 engine is emulated, many times slower: a cluster takes long to start there, and its nodes are amd64 as on Intel servers.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var progress: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(log.enumerated()), id: \.offset) { index, line in
                        Text(verbatim: line).id(index)
                    }
                }
                .font(.code(-2))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 110)
            .onChange(of: log.count) { proxy.scrollTo(log.count - 1, anchor: .bottom) }
        }
    }

    @ViewBuilder private var clusters: some View {
        Section {
            if existing.isEmpty {
                Text(listing ? "Looking…" : "None yet.").foregroundStyle(.secondary)
            }
            ForEach(existing) { cluster in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: cluster.name)
                        Text(verbatim: [cluster.engine.title, cluster.status, cluster.context].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if removing.contains(cluster.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Delete…", role: .destructive) { deleting = cluster }
                            .disabled(working != nil)
                    }
                }
            }
        } header: {
            HStack {
                Text("Clusters on This Engine")
                Spacer()
                if listing && !existing.isEmpty { ProgressView().controlSize(.mini) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem = problem ?? blocker {
                Label { Text(verbatim: problem).lineLimit(3).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(self.problem == nil ? .secondary : StudioColor.failure)
            }
            Spacer()
            if working != nil {
                ProgressView().controlSize(.small)
                Button("Stop") { working?.cancel() }
            } else {
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(blocker != nil)
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Checks

    private var options: KubeLocalClusters.Options {
        .init(engine: engine, name: name.trimmingCharacters(in: .whitespaces), workers: workers, version: version, ingressPorts: ingressPorts)
    }

    /// What keeps Create from starting, said plainly.
    private var blocker: String? {
        let _ = installs
        if let problem = KubeLocalClusters.problem(withName: options.name) { return problem }
        if taken.contains(engine.context(options.name)) || existing.contains(where: { $0.engine == engine && $0.name == options.name }) {
            return String(localized: "The kubeconfig has \(engine.context(options.name)) already.")
        }
        if !KubeLocalClusters.isVersion(version) { return String(localized: "Write the version as v1.31.0.") }
        if engine.program() == nil { return String(localized: "Download \(engine.title) first.") }
        if engine.needsDockerCommand, DockerCommand.executable == nil { return String(localized: "Install the docker command first.") }
        guard let docker, answering.contains(docker) else { return String(localized: "Choose a Docker Engine that is running.") }
        return nil
    }

    private var setting: KubeLocalClusters.Setting {
        KubeLocalClusters.Setting(docker: engines.first { $0.id == docker }?.socket)
    }

    // MARK: Work

    private func findEngines() async {
        lookingForEngines = true
        defer { lookingForEngines = false }
        let contexts = try? await DockerCommand.run(["context", "ls", "--format", "{{json .}}"])
        let found = DockerEndpoints.found(contexts: contexts?.status == 0 ? contexts?.output : nil, studio: ContainerService.shared.engine.socket,
                                            intel: ContainerService.intel.engine.socket)
        var live: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for endpoint in found { group.addTask { (endpoint.id, await ContainersPage.answers(endpoint)) } }
            for await (id, answered) in group where answered { live.insert(id) }
        }
        engines = found
        answering = live
        // AI Studio's own engine when it runs, else the one docker uses, else any that answers.
        docker = (found.first { $0.isStudio && !$0.isIntel && live.contains($0.id) } ?? found.first { $0.isCurrent && live.contains($0.id) }
                  ?? found.first { live.contains($0.id) } ?? found.first)?.id
    }

    private func listClusters() async {
        guard docker != nil else { return }
        listing = true
        existing = await KubeLocalClusters.list(setting: setting)
        listing = false
    }

    private func download() {
        downloading = true
        problem = nil
        let release = engine.release
        Task {
            defer { downloading = false }
            do {
                try await release.install(try await release.latest())
                installs += 1
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func create() {
        problem = nil
        log = []
        let options = options
        let setting = setting
        let target = kubeconfig
        working = Task {
            defer { working = nil }
            do {
                let text = try await KubeLocalClusters.create(options, setting: setting) { line in
                    Task { @MainActor in log.append(line) }
                }
                let outcome = try await KubeConfigImport.merge(text, into: target)
                added(outcome)
                close()
            } catch is CancellationError {
                problem = String(localized: "Stopped. What was made may be left: delete it below.")
                await listClusters()
            } catch {
                problem = error.localizedDescription
                await listClusters()
            }
        }
    }

    private func delete(_ cluster: KubeLocalClusters.Cluster) {
        removing.insert(cluster.id)
        problem = nil
        let setting = setting
        let target = kubeconfig
        Task {
            defer { removing.remove(cluster.id) }
            do {
                try await KubeLocalClusters.delete(cluster, kubeconfig: target, setting: setting)
                deleted(cluster.context)
            } catch {
                problem = error.localizedDescription
            }
            await listClusters()
        }
    }
}
