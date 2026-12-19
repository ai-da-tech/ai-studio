import Kube
import StudioArt
import SwiftUI

/// Connect a Managed Cluster, as the kuberneties extension has it: Yandex Cloud, Amazon EKS, Google GKE or Azure AKS
/// through the cloud's own tool, signed in already; the clusters of its account are listed and the one chosen joins
/// the kubeconfig as an imported one does. AI Studio doesn't sign in: a tool that isn't says how to.
struct KubeCloudClusterSheet: View {
    let kubeconfig: URL
    let added: (KubeConfigImport.Outcome) -> Void
    let close: () -> Void

    @State private var provider = KubeCloudClusters.Provider.yandex
    @State private var scope = ""
    @State private var clusters: [KubeCloudClusters.Cluster]?
    @State private var picked: KubeCloudClusters.Cluster.ID?
    @State private var folders: [(id: String, name: String)] = []
    @State private var internalAddress = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Cloud", selection: $provider) {
                        ForEach(KubeCloudClusters.Provider.allCases) { Text(verbatim: $0.title).tag($0) }
                    }
                    tool
                    if let scopeTitle = provider.scopeTitle {
                        HStack {
                            TextField(scopeTitle, text: $scope, prompt: provider == .amazon ? Text(verbatim: "eu-central-1") : Text("The tool’s default"))
                            if provider == .yandex, !folders.isEmpty {
                                Menu("Folders") {
                                    ForEach(folders, id: \.id) { folder in
                                        Button("\(folder.name) (\(folder.id))") { scope = folder.id; list() }
                                    }
                                }
                                .fixedSize()
                            }
                        }
                    }
                } header: {
                    Text("Connect a Managed Cluster").font(.headline)
                } footer: {
                    Text("The tool lists the clusters of the account it is signed in to; AI Studio doesn’t sign in. The kubeconfig it writes runs the tool for tokens.")
                }
                .disabled(working)
                if let clusters {
                    Section("Clusters") {
                        if clusters.isEmpty {
                            (provider == .yandex ? Text("None in this folder. Choose another under Folders.") : Text("None for this account here."))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(clusters) { cluster in
                            row(cluster)
                        }
                    }
                    if provider == .yandex, let cluster = chosen {
                        Section {
                            Picker("API Address", selection: $internalAddress) {
                                Text("Public").tag(false)
                                Text("Internal").tag(true)
                            }
                            .pickerStyle(.segmented)
                        } footer: {
                            cluster.isPublic ? Text("The internal address is reached from inside the cloud’s network or over a VPN.")
                                : Text("The cluster has no public address: it is reached from inside the cloud’s network or over a VPN.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 600, height: clusters == nil ? 330 : 560)
        .onChange(of: provider) {
            clusters = nil
            picked = nil
            folders = []
            problem = nil
            scope = ""
            if provider == .amazon { Task { scope = await KubeCloudClusters.awsRegion() ?? "" } }
        }
    }

    @ViewBuilder private var tool: some View {
        if let program = provider.program() {
            LabeledContent(provider.command) {
                Text(verbatim: program.path(percentEncoded: false)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        } else {
            HStack {
                Text("\(provider.command) isn’t on this Mac.").foregroundStyle(.secondary)
                Spacer()
                Link("How to Install", destination: provider.installation)
            }
        }
    }

    private func row(_ cluster: KubeCloudClusters.Cluster) -> some View {
        Button {
            picked = cluster.id
            internalAddress = !cluster.isPublic
        } label: {
            HStack {
                Image(systemName: picked == cluster.id ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked == cluster.id ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: cluster.name)
                    let details = [cluster.status, cluster.location, cluster.id == cluster.name ? nil : cluster.id].compactMap { $0 }
                    if !details.isEmpty {
                        Text(verbatim: details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var chosen: KubeCloudClusters.Cluster? { clusters?.first { $0.id == picked } }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem {
                Label { Text(verbatim: problem).lineLimit(4).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
            Button("List Clusters") { list() }
                .disabled(working || provider.program() == nil || (provider == .amazon && scope.trimmingCharacters(in: .whitespaces).isEmpty))
            Button("Connect") { connect() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(working || chosen == nil)
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func list() {
        working = true
        problem = nil
        picked = nil
        let provider = provider
        let scope = scope
        Task {
            defer { working = false }
            do {
                let found = try await KubeCloudClusters.list(provider, scope: scope)
                clusters = found
                if found.count == 1 { picked = found[0].id; internalAddress = !found[0].isPublic }
                if provider == .yandex, folders.isEmpty { folders = (try? await KubeCloudClusters.yandexFolders()) ?? [] }
            } catch {
                clusters = nil
                problem = error.localizedDescription
            }
        }
    }

    private func connect() {
        guard let cluster = chosen else { return }
        working = true
        problem = nil
        let target = kubeconfig
        let internalAddress = provider == .yandex && internalAddress
        let project = provider == .google ? scope : nil
        Task {
            defer { working = false }
            do {
                let text = try await KubeCloudClusters.kubeconfig(cluster, internalAddress: internalAddress, project: project)
                added(try await KubeConfigImport.merge(text, into: target))
                close()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Which of the two sheets making a cluster is open.
enum KubeClusterMaking: String, Identifiable {
    case local, cloud, k3s
    var id: String { rawValue }
}

/// The sheet for `making`, with what the kubeconfig has.
struct KubeClusterMakingSheet: View {
    let making: KubeClusterMaking
    let kubeconfig: URL
    let added: (KubeConfigImport.Outcome) -> Void
    let deleted: (String) -> Void
    let close: () -> Void
    @State private var taken: Set<String>?

    var body: some View {
        Group {
            switch making {
            case .local:
                if let taken {
                    KubeLocalClusterSheet(kubeconfig: kubeconfig, taken: taken, added: added, deleted: deleted, close: close)
                } else {
                    ProgressView().frame(width: 600, height: 640)
                }
            case .cloud:
                KubeCloudClusterSheet(kubeconfig: kubeconfig, added: added, close: close)
            case .k3s:
                if let taken {
                    KubeK3sSheet(kubeconfig: kubeconfig, taken: taken, added: added, close: close)
                } else {
                    ProgressView().frame(width: 640, height: 600)
                }
            }
        }
        .task {
            let path = kubeconfig.path(percentEncoded: false)
            let contexts = FileManager.default.fileExists(atPath: path) ? (try? await KubeConfig.load(path: path).contexts) ?? [] : []
            taken = Set(contexts.map(\.name))
        }
    }
}

extension KubeConfigImport.Outcome {
    /// What joined the kubeconfig, a line each: the contexts, those renamed, the copy kept.
    var summary: String {
        var lines = [String(localized: "Added: \(added.joined(separator: ", ")).")]
        for (old, new) in renamed.sorted(by: { $0.key < $1.key }) {
            lines.append(String(localized: "\(old) was there already; the new one is \(new)."))
        }
        if let backup { lines.append(String(localized: "The old file is kept as \(backup.lastPathComponent).")) }
        return lines.joined(separator: "\n")
    }
}
