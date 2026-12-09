import AppKit
import CodeEditing
import Kube
import Observation
import StudioArt
import SwiftUI

/// A cluster's Helm releases as the user left them: what was read, the search, the picked release and its history.
@MainActor
@Observable
final class KubeHelmState {
    enum Tab: String { case notes, values, manifest, history }

    var releases: [KubeHelmRelease] = []
    var loading = false
    var error: String?
    var search = ""
    var picked: String?
    var tab = Tab.values
    /// Values with the chart's own laid under them, as the release runs with them.
    var allValues = false
    var history: [KubeHelmRelease] = []
    var readFor = ""

    var shown: [KubeHelmRelease] {
        let words = search.lowercased().split(separator: " ")
        guard !words.isEmpty else { return releases }
        return releases.filter { release in
            let text = "\(release.name) \(release.namespace) \(release.chart) \(release.chartVersion) \(release.appVersion) \(release.status)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    var pickedRelease: KubeHelmRelease? { releases.first { $0.id == picked } }

    func load(_ client: KubeClient, namespace: String, filter: [String]) async {
        loading = true
        defer { loading = false }
        do {
            if !namespace.isEmpty {
                releases = try await client.helmReleases(namespace: namespace)
            } else if !filter.isEmpty {
                var all: [KubeHelmRelease] = []
                for name in filter { all += try await client.helmReleases(namespace: name) }
                releases = all
            } else {
                releases = try await client.helmReleases(namespace: nil)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadHistory(_ client: KubeClient) async {
        guard let release = pickedRelease else { history = []; return }
        history = (try? await client.helmHistory(release.name, namespace: release.namespace)) ?? [release]
    }
}

/// The Helm releases of a cluster, read from the Secrets Helm keeps them in: name, chart, versions, status; the
/// picked one's notes, values (given, or all with the chart's), manifest and history, rolled back or uninstalled
/// through helm where the project allows changes.
struct KubeHelmPage: View {
    @Bindable var cluster: KubeCluster
    @Bindable var state: KubeHelmState
    let editProject: () -> Void
    @State private var sortOrder = [KeyPathComparator(\KubeHelmRelease.name)]
    @State private var installing = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            RememberedSplit(storageKey: "KubeDetailsShare", minLeading: 320, minTrailing: 320, defaultFraction: 0.4,
                            hidesTrailing: state.pickedRelease == nil || cluster.client == nil) {
                table.frame(maxWidth: .infinity, maxHeight: .infinity)
            } trailing: {
                if let release = state.pickedRelease, let client = cluster.client {
                    KubeHelmReleaseView(cluster: cluster, state: state, release: release, client: client, editProject: editProject)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
        }
        .sheet(isPresented: $installing) { installSheet }
        .task(id: "\(cluster.namespace)|\(cluster.client != nil)") {
            guard let client = cluster.client else { return }
            if state.readFor != cluster.namespace { state.releases = [] }
            state.readFor = cluster.namespace
            await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
            #if DEBUG
            if cluster.allowsChanges, UserDefaults.standard.string(forKey: "StudioKubeHelmInstall") != nil { installing = true }
            // `-StudioKubePick prefix` picks that release, `-StudioKubeHelmTab tab` opens that tab: for screenshots.
            if state.picked == nil, let wanted = UserDefaults.standard.string(forKey: "StudioKubePick") {
                state.picked = state.releases.first { $0.name.contains(wanted) }?.id
                if let tab = UserDefaults.standard.string(forKey: "StudioKubeHelmTab").flatMap(KubeHelmState.Tab.init(rawValue:)) { state.tab = tab }
            }
            #endif
        }
    }

    private var installSheet: some View {
        KubeHelmInstallSheet(cluster: cluster, close: { installing = false }) { id in
            guard let client = cluster.client else { return }
            state.search = ""
            await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
            state.picked = id
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "ferry").foregroundStyle(.secondary)
            Text("Helm Releases").font(.headline)
            Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
            Spacer()
            Picker("Namespace", selection: $cluster.namespace) {
                if cluster.namespaceFilter.isEmpty { Text("All namespaces").tag("") } else { Text("All allowed").tag("") }
                ForEach(cluster.namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .frame(maxWidth: 240)
            if cluster.allowsChanges {
                Button { installing = true } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Install a chart from Artifact Hub")
                    .accessibilityLabel("Install a Chart")
            } else {
                Menu {
                    Section("\(cluster.context.name) is read only in this project") {
                        Button("Allow Changes in the Project’s Settings…", action: editProject)
                    }
                } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("\(cluster.context.name) is read only in this project")
            }
            TextField("Search", text: $state.search, prompt: Text("Search"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
            if state.loading {
                ProgressView().controlSize(.small)
            } else {
                Text(verbatim: "\(state.shown.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            Button {
                Task { if let client = cluster.client { await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) } }
            } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help("Read again")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var table: some View {
        Group {
            if let error = state.error, state.releases.isEmpty {
                ContentUnavailableView { Label("Can't read the releases", systemImage: "exclamationmark.triangle") } description: { Text(verbatim: error) }
            } else if !state.loading, state.releases.isEmpty {
                ContentUnavailableView("No Helm releases", systemImage: "ferry",
                                       description: Text("Helm keeps its releases in Secrets labelled owner=helm; there are none here."))
            } else {
                Table(state.shown.sorted(using: sortOrder), selection: $state.picked, sortOrder: $sortOrder) {
                    TableColumn("Name", value: \.name) { Text(verbatim: $0.name).help($0.name) }
                        .width(min: 100, ideal: 160)
                    TableColumn("Namespace", value: \.namespace) { Text(verbatim: $0.namespace).foregroundStyle(.secondary) }
                        .width(min: 70, ideal: 100)
                    TableColumn("Chart", value: \.chart) { Text(verbatim: $0.chart) }
                        .width(min: 60, ideal: 90)
                    TableColumn("Version", value: \.chartVersion) { Text(verbatim: $0.chartVersion).foregroundStyle(.secondary) }
                        .width(min: 50, ideal: 70)
                    TableColumn("App Version", value: \.appVersion) { Text(verbatim: $0.appVersion).foregroundStyle(.secondary) }
                        .width(min: 50, ideal: 80)
                    TableColumn("Revision", value: \.revision) { Text(verbatim: "\($0.revision)").monospacedDigit() }
                        .width(min: 40, ideal: 60)
                        .width(min: 50, ideal: 60)
                    TableColumn("Status", value: \.status) { KubeHelmStatus(status: $0.status) }
                    TableColumn("Updated", value: \.updatedSort) { release in
                        Text(verbatim: release.updated.map { $0.formatted(.relative(presentation: .named)) } ?? "—").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

extension KubeHelmRelease {
    var updatedSort: Double { updated?.timeIntervalSince1970 ?? 0 }
}

struct KubeHelmStatus: View {
    let status: String

    var body: some View {
        Text(verbatim: status)
            .foregroundStyle(status == "deployed" ? StudioColor.success : status == "failed" ? StudioColor.failure
                             : status.hasPrefix("pending") || status == "uninstalling" ? Color.orange : .secondary)
    }
}

/// One release: what it is, and its notes, values, manifest and history.
private struct KubeHelmReleaseView: View {
    let cluster: KubeCluster
    @Bindable var state: KubeHelmState
    let release: KubeHelmRelease
    let client: KubeClient
    let editProject: () -> Void
    @State private var asked: Asked?
    @State private var upgrading = false
    @State private var working: String?
    @State private var problem: String?

    enum Asked: Identifiable {
        case rollback(Int), uninstall
        var id: String { if case .rollback(let revision) = self { "rollback\(revision)" } else { "uninstall" } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: release.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).textSelection(.enabled)
                KubeHelmStatus(status: release.status).font(.callout)
                Spacer()
                if let working {
                    ProgressView().controlSize(.small)
                    Text(verbatim: working).foregroundStyle(.secondary).font(.callout)
                }
                Menu {
                    Button("Edit Values and Upgrade…") { upgrading = true }
                        .disabled(!cluster.allowsChanges)
                    Button("Uninstall…", role: .destructive) { asked = .uninstall }
                        .disabled(!cluster.allowsChanges)
                    if !cluster.allowsChanges {
                        Divider()
                        Section("\(cluster.context.name) is read only in this project") {
                            Button("Allow Changes in the Project’s Settings…", action: editProject)
                        }
                    }
                } label: { Image(systemName: "slider.horizontal.3") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Change…")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            HStack(spacing: 8) {
                Text(verbatim: release.appVersion.isEmpty ? "\(release.chart) \(release.chartVersion)" : "\(release.chart) \(release.chartVersion) · app \(release.appVersion)")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .help("\(release.chart) \(release.chartVersion), app \(release.appVersion)")
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.top, 2)
            HStack {
                Picker("Show", selection: $state.tab) {
                    Text("Values").tag(KubeHelmState.Tab.values)
                    Text("Manifest").tag(KubeHelmState.Tab.manifest)
                    Text("Notes").tag(KubeHelmState.Tab.notes)
                    Text("History").tag(KubeHelmState.Tab.history)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled).lineLimit(4) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch state.tab {
            case .values:
                VStack(spacing: 0) {
                    HStack {
                        Picker("Values", selection: $state.allValues) {
                            Text("Given").tag(false)
                            Text("All, with the Chart’s").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(values, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("Copy the values")
                        if cluster.allowsChanges {
                            Button("Edit…") { upgrading = true }
                                .help("Edit the values given and upgrade the release with helm")
                        }
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    code(values, file: "values.yaml")
                }
            case .manifest:
                code(release.manifest, file: "manifest.yaml")
            case .notes:
                if release.notes.isEmpty {
                    Text("The chart has no notes.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    code(release.notes, file: "NOTES.txt")
                }
            case .history:
                history
            }
        }
        .task(id: "\(release.id)|\(release.revision)") {
            await state.loadHistory(client)
            #if DEBUG
            if cluster.allowsChanges, UserDefaults.standard.string(forKey: "StudioKubeHelmUpgrade") != nil { upgrading = true }
            #endif
        }
        .sheet(isPresented: $upgrading) {
            KubeHelmUpgradeSheet(cluster: cluster, release: release, client: client, close: { upgrading = false }) {
                await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                await state.loadHistory(client)
            }
        }
        .confirmationDialog(title, isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { asked in
            switch asked {
            case .rollback: Button("Roll Back") { Task { await run(asked) } }
            case .uninstall: Button("Uninstall", role: .destructive) { Task { await run(asked) } }
            }
        } message: { asked in
            switch asked {
            case .rollback(let revision):
                Text("helm rollback puts revision \(revision)'s manifest and values back as a new revision, and waits for it.")
            case .uninstall:
                Text("helm uninstall deletes what the release made, and the release with its history.")
            }
        }
    }

    private var values: String {
        let node = state.allValues ? release.allValues : release.values
        if case .object(let fields) = node, fields.isEmpty { return "# No values were given; the chart's own are used." }
        return KubeYAMLWriter.yaml(node)
    }

    private var title: String {
        switch asked {
        case .rollback(let revision): String(localized: "Roll \(release.name) back to revision \(revision)?")
        case .uninstall: String(localized: "Uninstall \(release.name)?")
        case nil: ""
        }
    }

    private func code(_ text: String, file: String) -> some View {
        CodeEditorView(text: .constant(text), url: URL(filePath: "/helm/\(release.name)/\(file)"), isEditable: false)
    }

    /// A revision in the history table, which tells them apart by number: they share the release's id.
    private struct Revision: Identifiable {
        let release: KubeHelmRelease
        var id: Int { release.revision }
    }

    private var history: some View {
        Table(state.history.map(Revision.init)) {
            TableColumn("Revision") { Text(verbatim: "\($0.release.revision)").monospacedDigit() }.width(min: 50, ideal: 60)
            TableColumn("") { row in
                let revision = row.release
                if revision.revision != release.revision {
                    Button("Roll Back…") { asked = .rollback(revision.revision) }
                        .controlSize(.small)
                        .disabled(!cluster.allowsChanges || working != nil)
                        .help(cluster.allowsChanges ? String(localized: "Roll back to this revision with helm") : String(localized: "\(cluster.context.name) is read only in this project"))
                }
            }
            .width(min: 90, ideal: 90)
            TableColumn("Updated") { Text(verbatim: $0.release.updated?.formatted(date: .abbreviated, time: .shortened) ?? "—") }
            TableColumn("Status") { KubeHelmStatus(status: $0.release.status) }
            TableColumn("Chart") { Text(verbatim: "\($0.release.chart) \($0.release.chartVersion)") }
            TableColumn("App Version") { Text(verbatim: $0.release.appVersion) }
            TableColumn("Description") { Text(verbatim: $0.release.description).help($0.release.description) }
        }
    }

    private func run(_ asked: Asked) async {
        let arguments: [String]
        switch asked {
        case .rollback(let revision):
            arguments = KubeHelmCommand.rollback(release, to: revision)
            working = String(localized: "Rolling back…")
        case .uninstall:
            arguments = KubeHelmCommand.uninstall(release)
            working = String(localized: "Uninstalling…")
        }
        defer { working = nil }
        do {
            _ = try await KubeHelmCommand.run(arguments, context: cluster.context.name, kubeconfig: cluster.kubeconfig)
            problem = nil
            await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
            await state.loadHistory(client)
        } catch {
            problem = error.localizedDescription
        }
    }
}
