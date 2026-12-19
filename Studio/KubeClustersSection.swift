import AppKit
import Kube
import StudioArt
import SwiftUI

/// Adding clusters to a kubeconfig — another kubeconfig from a file or the clipboard, or a new cluster made here —
/// as a form's section: the same in the MCP catalog's Kubernetes and behind + on the Kubernetes page.
struct KubeClustersSection: View {
    /// The kubeconfig the clusters join.
    let kubeconfig: URL
    /// What joined it, to say so and to allow its contexts.
    let added: (KubeConfigImport.Outcome) -> Void
    /// A context deleted with the cluster made here.
    var deleted: (String) -> Void = { _ in }
    @State private var importing = false
    @State private var imported: String?
    @State private var importProblem: String?
    @State private var makingCluster: KubeClusterMaking?

    var body: some View {
        Section {
            HStack {
                Button("From a File…") { importKubeconfig(fromFile: true) }
                Button("From the Clipboard") { importKubeconfig(fromFile: false) }
                Spacer()
                Menu("New Cluster") {
                    Button("Create a Local Cluster…") { makingCluster = .local }
                    Button("Connect a Managed Cluster…") { makingCluster = .cloud }
                    Button("Install k3s on Your Servers…") { makingCluster = .k3s }
                }
                .fixedSize()
                if importing { ProgressView().controlSize(.small) }
            }
            if let imported {
                Text(verbatim: imported).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let importProblem {
                Text(verbatim: importProblem).font(.callout).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            }
        } header: {
            Text("Add Clusters to the Kubeconfig")
        } footer: {
            Text("Another kubeconfig’s clusters join \(kubeconfig.path(percentEncoded: false)); a copy of it is kept first, and names it has already get a number.")
        }
        #if DEBUG
        // `-StudioSheet newCluster` (in the catalog's Kubernetes) opens Connect a Managed Cluster, for screenshots.
        .onAppear { if DebugSheet.wants("newCluster") { makingCluster = .cloud } }
        #endif
        .sheet(item: $makingCluster) { making in
            KubeClusterMakingSheet(making: making, kubeconfig: kubeconfig, added: { report($0) }, deleted: deleted) { makingCluster = nil }
        }
    }

    /// Another kubeconfig, from a file or the clipboard, merged into this one.
    private func importKubeconfig(fromFile: Bool) {
        imported = nil
        importProblem = nil
        let text: String
        if fromFile {
            let panel = NSOpenPanel()
            panel.title = String(localized: "Add Clusters from a Kubeconfig")
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
            panel.showsHiddenFiles = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            guard let read = try? String(contentsOf: url, encoding: .utf8) else {
                importProblem = String(localized: "The file couldn’t be read as text.")
                return
            }
            text = read
        } else {
            guard let copied = NSPasteboard.general.string(forType: .string), !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                importProblem = String(localized: "The clipboard holds no text.")
                return
            }
            text = copied
        }
        importing = true
        let target = kubeconfig
        Task {
            defer { importing = false }
            do {
                report(try await KubeConfigImport.merge(text, into: target))
            } catch {
                importProblem = error.localizedDescription
            }
        }
    }

    private func report(_ outcome: KubeConfigImport.Outcome) {
        importProblem = nil
        imported = outcome.added.isEmpty ? String(localized: "No new contexts in it.") : outcome.summary
        added(outcome)
    }
}

/// + on the Kubernetes page: the project's Kubernetes server is there already, so its clusters are added — in the
/// sheet the catalog shows for Kubernetes, not a menu of its own.
struct KubeAddClustersSheet: View {
    let kubeconfig: URL
    let added: (KubeConfigImport.Outcome) -> Void
    let deleted: (String) -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Add Clusters", subtitle: "They join the project’s Kubernetes server and its kubeconfig")
            Divider()
            Form {
                KubeClustersSection(kubeconfig: kubeconfig, added: added, deleted: deleted)
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done", action: close)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 300)
    }
}
