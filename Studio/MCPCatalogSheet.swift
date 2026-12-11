import AppKit
import Kube
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// Adding an MCP server from AI Studio's catalog: pick the system, fill in what it asks for.
struct MCPCatalogSheet: View {
    let takenNames: Set<String>
    /// Values a preset starts with, by preset id, such as the Jira account of the project's Jira source.
    var prefill: [String: [String: String]] = [:]
    /// The section the list opens on, such as Databases on the Databases page.
    var starting: MCPPreset.Category?
    /// The servers offered: the whole catalog, or a page's own kinds — Databases offers only what it shows.
    var presets: [MCPPreset] = MCPCatalog.presets
    let finish: (MCPServerConfig?) -> Void
    @State private var chosen = MCPCatalog.presets[0]
    @State private var values: [String: String] = [:]
    @State private var name = ""
    @State private var importing = false
    @State private var imported: String?
    @State private var importProblem: String?
    @State private var makingCluster: KubeClusterMaking?

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Add MCP Server", subtitle: "Ready-made servers for the systems agents work with")
            Divider()
            HStack(spacing: 0) {
                List(selection: Binding(get: { chosen.id }, set: { id in if let preset = presets.first(where: { $0.id == id }) { choose(preset) } })) {
                    ForEach(MCPPreset.Category.allCases.filter { category in presets.contains { $0.category == category } }, id: \.self) { category in
                        Section(category.title) {
                            ForEach(presets.filter { $0.category == category }) { preset in
                                Label(preset.name, systemImage: preset.symbol)
                                    .tag(preset.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .frame(width: 200)
                Divider()
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: chosen.summary)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                if !chosen.needs.isEmpty {
                                    Label { Text("Needs \(chosen.needs)") } icon: { Image(systemName: "shippingbox") }
                                }
                                Link(destination: chosen.docs) {
                                    Label("Documentation", systemImage: "book")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        labeled("Name") {
                            TextField("Name", text: $name, prompt: Text(verbatim: freeName))
                        }
                        if chosen.id == "atlassian" {
                            MCPProgramStatus(setup: .atlassian, purpose: "agents get its Jira and Confluence tools")
                        }
                        if chosen.id == "figma", !(values["FIGMA_CLIENT_ID"] ?? "").isEmpty {
                            FigmaSignIn { (values["FIGMA_CLIENT_ID"] ?? "", values["FIGMA_CLIENT_SECRET"] ?? "") }
                        }
                        if chosen.id == "kubernetes" {
                            MCPProgramStatus(setup: .kubernetes, purpose: "agents get its cluster tools")
                        }
                    }
                    if chosen.id == "kubernetes" {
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
                            Text("Another kubeconfig’s clusters join \(kubeconfigTarget.path(percentEncoded: false)); a copy of it is kept first, and names it has already get a number.")
                        }
                    }
                    // Products of one server, such as Jira and Confluence, each in a section of its own that can
                    // be turned on alone.
                    ForEach(Array(chosen.sections.enumerated()), id: \.offset) { index, section in
                        Section {
                            ForEach(section.fields.filter { chosen.shows($0, values) }) { field in
                                fieldView(field)
                            }
                        } header: {
                            if let title = section.title { Text(verbatim: title) }
                        } footer: {
                            if index == chosen.sections.count - 1 {
                                Text("Passwords and tokens go to the keychain; the project keeps only a reference to them.")
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .id(chosen.id)
            }
            Divider()
            HStack {
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Add Server") { finish(chosen.server(named: serverName, values: values)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
            .padding(16)
        }
        .frame(width: 720, height: 560)
        .sheet(item: $makingCluster) { making in
            KubeClusterMakingSheet(making: making, kubeconfig: kubeconfigTarget, added: { report($0) }, deleted: { _ in }) { makingCluster = nil }
        }
        .onAppear {
            #if DEBUG
            // `-StudioMCPPreset atlassian` opens on that preset, for screenshots.
            if let id = UserDefaults.standard.string(forKey: "StudioMCPPreset"), let preset = MCPCatalog.presets.first(where: { $0.id == id }) {
                choose(preset)
                return
            }
            #endif
            choose(starting.flatMap { category in presets.first { $0.category == category } } ?? presets.first ?? chosen)
        }
    }

    @ViewBuilder private func fieldView(_ field: MCPPreset.Field) -> some View {
        let binding = Binding(get: { values[field.id] ?? field.defaultValue }, set: { values[field.id] = $0 })
        switch field.kind {
        case .text:
            labeled(field.label) { TextField(field.label, text: binding, prompt: Text(verbatim: field.placeholder)) }
        case .secret:
            labeled(field.label) { SecureField(field.label, text: binding, prompt: Text(verbatim: field.placeholder)) }
        case .toggle:
            Toggle(field.label, isOn: Binding(get: { binding.wrappedValue == "true" }, set: { binding.wrappedValue = $0 ? "true" : "false" }))
        }
    }

    /// The label over a field as wide as the form: a hint right-aligned beside its label read as a value filled in.
    private func labeled<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: label)
            field()
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
    }

    private func labeled<Field: View>(_ label: LocalizedStringKey, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
            field()
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
    }

    /// The preset's name, or the first free one after it — mongodb-2 beside a mongodb — so a second database of
    /// a kind is added without thinking of a name.
    private var freeName: String {
        guard takenNames.contains(chosen.id) else { return chosen.id }
        return (2...).lazy.map { "\(chosen.id)-\($0)" }.first { !takenNames.contains($0) }!
    }

    private var serverName: String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? freeName : typed
    }

    private var problem: LocalizedStringKey? {
        if takenNames.contains(serverName) { return "The project already has a server with this name." }
        if let field = chosen.missing(values).first { return "Fill in \(field.label)." }
        return nil
    }

    /// The kubeconfig the server will read: the one typed in, else ~/.kube/config.
    private var kubeconfigTarget: URL {
        let typed = (values["KUBECONFIG"] ?? "").split(separator: ":").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return typed.isEmpty ? KubeConfigImport.defaultTarget : URL(filePath: (typed as NSString).expandingTildeInPath)
    }

    /// Another kubeconfig, from a file or the clipboard, merged into the server's; the contexts it adds join the
    /// allowed ones when the field lists some.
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
        let target = kubeconfigTarget
        Task {
            defer { importing = false }
            do {
                report(try await KubeConfigImport.merge(text, into: target))
            } catch {
                importProblem = error.localizedDescription
            }
        }
    }

    /// Says what joined the kubeconfig; the contexts join the allowed ones when the field lists some.
    private func report(_ outcome: KubeConfigImport.Outcome) {
        importProblem = nil
        let allowed = (values["KUBE_CONTEXTS_ALLOWED"] ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        if !allowed.isEmpty {
            values["KUBE_CONTEXTS_ALLOWED"] = (allowed + outcome.added.filter { !allowed.contains($0) }).joined(separator: ", ")
        }
        imported = outcome.summary
    }

    private func choose(_ preset: MCPPreset) {
        chosen = preset
        values = prefill[preset.id] ?? [:]
        name = ""
        imported = nil
        importProblem = nil
    }
}

extension MCPPreset.Category {
    var title: LocalizedStringKey {
        switch self {
        case .code: "Code"
        case .design: "Design"
        case .work: "Work"
        case .infrastructure: "Infrastructure"
        case .streaming: "Streaming"
        case .databases: "Databases"
        case .storage: "Storage"
        }
    }
}

extension MCPPreset {
    var symbol: String {
        switch id {
        case "github", "gitlab": "arrow.triangle.branch"
        case "atlassian": "checklist"
        case "kubernetes": "server.rack"
        case "figma": "paintbrush.pointed"
        case "kafka": "wave.3.right"
        case "apm": "waveform.path.ecg"
        case "vault": "lock.shield"
        case "rabbitmq": "tray.2"
        case "s3": "externaldrive"
        default: "cylinder.split.1x2"
        }
    }
}
