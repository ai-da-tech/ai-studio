import CodeEditing
import Environments
import Kube
import StudioArt
import SwiftUI

/// Edit Values of a Helm release, then helm upgrade with them, as the kuberneties extension's Edit Values: the values
/// given before, as YAML, replaced by what is written here. The chart is the one the release keeps (the same version,
/// no repository needed) or one from a repository or registry, at a version. Review Changes runs a server dry run and
/// shows the manifest it would make against the release's; Upgrade runs it for real and waits.
struct KubeHelmUpgradeSheet: View {
    let cluster: KubeCluster
    let release: KubeHelmRelease
    let client: KubeClient
    let close: () -> Void
    /// Reads the releases again once helm changed one.
    let upgraded: () async -> Void

    enum Source: Hashable { case stored, repository }

    @State private var text: String
    @State private var stored: KubeHelmStoredChart?
    @State private var source = Source.repository
    @State private var reference: String
    @State private var version: String
    @State private var review: [KubeYAML.Line]?
    @State private var working: String?
    @State private var problem: String?

    init(cluster: KubeCluster, release: KubeHelmRelease, client: KubeClient, close: @escaping () -> Void, upgraded: @escaping () async -> Void) {
        self.cluster = cluster
        self.release = release
        self.client = client
        self.close = close
        self.upgraded = upgraded
        let given: String = if case .object(let fields) = release.values, fields.isEmpty { "" } else { KubeYAMLWriter.yaml(release.values) }
        _text = State(initialValue: given)
        _reference = State(initialValue: release.chart)
        _version = State(initialValue: release.chartVersion)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if let review {
                    if review.isEmpty {
                        Text("The manifest stays as it is.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        KubeDiffList(lines: review)
                    }
                } else {
                    CodeEditorView(text: $text, url: URL(filePath: "/helm/\(release.name)/values.yaml"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 820, height: 640)
        .task {
            if let chart = try? await client.helmStoredChart(release), chart.isUsable {
                stored = chart
                source = .stored
            }
            #if DEBUG
            if let edit = UserDefaults.standard.string(forKey: "StudioKubeHelmUpgrade")?.components(separatedBy: "=>"), edit.count == 2 {
                text = edit[0].isEmpty ? text + edit[1].replacingOccurrences(of: "\\n", with: "\n") : text.replacingOccurrences(of: edit[0], with: edit[1])
                await run(dryRun: true)
            }
            #endif
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "ferry").foregroundStyle(.secondary)
                Text("Upgrade \(release.name) in \(release.namespace)").font(.headline)
                Text(verbatim: "revision \(release.revision)").foregroundStyle(.tertiary)
                Spacer()
            }
            HStack(spacing: 8) {
                Picker("Chart", selection: $source) {
                    if let stored {
                        Text("Kept in the release: \(stored.name) \(stored.version)").tag(Source.stored)
                    }
                    Text("From a repository or registry").tag(Source.repository)
                }
                .fixedSize()
                if source == .repository {
                    TextField("Chart", text: $reference, prompt: Text("repo/chart, oci://… or a folder"))
                        .textFieldStyle(.roundedBorder)
                    TextField("Version", text: $version, prompt: Text("the newest"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                } else {
                    Spacer()
                }
            }
            .disabled(review != nil)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled).lineLimit(4) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
            } else if let working {
                Text(verbatim: working).foregroundStyle(.secondary)
            } else if review != nil {
                Text("Checked by the cluster, not applied yet").foregroundStyle(.secondary)
            } else {
                Text("These values replace those given before; the chart's own stay under them. Secrets are left out of the review.")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if working != nil { ProgressView().controlSize(.small) }
            if review != nil {
                Button("Back to Editing") { review = nil }
                    .disabled(working != nil)
                Button("Upgrade") { Task { await run(dryRun: false) } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(working != nil)
            } else {
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Review Changes") { Task { await run(dryRun: true) } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(working != nil || source == .repository && reference.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// helm upgrade with the values written to a file only the user can read, and the kept chart written out
    /// beside it; both deleted as helm ends.
    private func run(dryRun: Bool) async {
        working = dryRun ? String(localized: "Asking the cluster…") : String(localized: "Upgrading, waiting for the release to be ready…")
        defer { working = nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "ai-studio-helm-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = folder.appending(path: "values.yaml")
            try Data(text.utf8).write(to: values)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: values.path(percentEncoded: false))
            let chart: String
            var chartVersion: String?
            if source == .stored, let stored {
                chart = try stored.write(into: folder.appending(path: "chart")).path(percentEncoded: false)
            } else {
                chart = (reference.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
                chartVersion = version.trimmingCharacters(in: .whitespaces)
            }
            let output = try await KubeHelmCommand.run(
                KubeHelmCommand.upgrade(release, chart: chart, version: chartVersion, valuesFile: values.path(percentEncoded: false), dryRun: dryRun),
                context: cluster.context.name, kubeconfig: cluster.kubeconfig)
            problem = nil
            if dryRun {
                guard let manifest = KubeHelmCommand.manifest(ofJSON: output) else {
                    problem = String(localized: "helm didn't print the release it would make.")
                    return
                }
                review = KubeYAML.diff(KubeManifest.withoutSecrets(release.manifest), KubeManifest.withoutSecrets(manifest))
            } else {
                await upgraded()
                close()
            }
        } catch {
            review = nil
            problem = error.localizedDescription
        }
    }
}
