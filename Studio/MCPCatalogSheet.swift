import AppKit
import Kube
import Store
import StudioArt
import StudioServers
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
    /// A server added from the catalog, opened again in its form with what it was added with; nil to add one.
    var editing: (server: MCPServerConfig, preset: MCPPreset, values: [String: String])?
    /// Leaves the form for the command and its variables as text, for what the form doesn't show.
    var editAsCommand: (() -> Void)?
    /// The project's folder, where its servers start: Check starts the server there too, as agents will.
    var workingDirectory: URL?
    let finish: (MCPServerConfig?) -> Void
    @State private var chosen = MCPCatalog.presets[0]
    @State private var values: [String: String] = [:]
    @State private var name = ""
    /// What the last pasted or opened Kafka client settings filled in, or why they filled nothing.
    @State private var importNote: String?

    var body: some View {
        VStack(spacing: 0) {
            if editing != nil {
                SheetHeader(title: "Edit MCP Server", subtitle: "Its settings as it was added; the name is how agents and the keychain know it")
            } else {
                SheetHeader(title: "Add MCP Server", subtitle: "Ready-made servers for the systems agents work with")
            }
            Divider()
            HStack(spacing: 0) {
                if editing == nil {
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
                }
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: Self.local(chosen.summary))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                if !chosen.needs.isEmpty {
                                    Label { Text("Needs \(Self.local(chosen.needs))") } icon: { Image(systemName: "shippingbox") }
                                }
                                Link(destination: chosen.docs) {
                                    Label("Documentation", systemImage: "book")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        labeled(LocalizedStringKey("Name")) {
                            TextField("Name", text: $name, prompt: Text(verbatim: freeName))
                        }
                        if chosen.id == "atlassian" {
                            MCPProgramStatus(setup: .atlassian, purpose: "agents get its Jira and Confluence tools")
                        }
                        if chosen.id == "figma", FigmaOAuth.builtIn != nil {
                            // AI Studio's own Figma app: the browser, and nothing to type.
                            FigmaSignIn()
                        } else if chosen.id == "figma", !(values["FIGMA_CLIENT_ID"] ?? "").isEmpty {
                            FigmaSignIn { (values["FIGMA_CLIENT_ID"] ?? "", values["FIGMA_CLIENT_SECRET"] ?? "") }
                        }
                        if chosen.id == "kubernetes-k8s-mcp" {
                            MCPProgramStatus(setup: .kubernetes, purpose: "agents get its cluster tools")
                        }
                    }
                    if chosen.id == "kubernetes" || chosen.id == "kubernetes-k8s-mcp" {
                        KubeClustersSection(kubeconfig: kubeconfigTarget, added: allow)
                    }
                    if chosen.id == "kafka" {
                        kafkaImport
                    }
                    // Products of one server, such as Jira and Confluence, each in a section of its own that can
                    // be turned on alone.
                    // With AI Studio's own Figma app, the token and the user's app stay out of the way.
                    ForEach(Array(chosen.sections.enumerated()).filter { _ in !(chosen.id == "figma" && FigmaOAuth.builtIn != nil) }, id: \.offset) { index, section in
                        Section {
                            ForEach(section.fields.filter { chosen.shows($0, values) }) { field in
                                fieldView(field)
                            }
                        } header: {
                            if let title = section.title { Text(verbatim: Self.local(title)) }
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
                } else {
                    MCPCheckButton(config: chosen.server(named: serverName, values: values), workingDirectory: workingDirectory)
                }
                Spacer()
                if let editAsCommand {
                    Button("Edit as Command…", action: editAsCommand)
                        .help("The command line and its variables as text, for settings the form doesn't have.")
                }
                Button("Cancel", role: .cancel) { finish(nil) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add Server" : "Save") { finish(chosen.server(named: serverName, values: values)) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
            .padding(16)
        }
        .frame(width: 720, height: 560)
        .onAppear {
            #if DEBUG
            // `-StudioMCPPreset atlassian` opens on that preset, for screenshots.
            if let id = UserDefaults.standard.string(forKey: "StudioMCPPreset"), let preset = MCPCatalog.presets.first(where: { $0.id == id }) {
                choose(preset)
                // `-StudioKafkaProperties <file>` fills the Kafka form from that file, as From a File… does.
                if let path = UserDefaults.standard.string(forKey: "StudioKafkaProperties") {
                    fillKafka((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
                }
                return
            }
            #endif
            if let editing {
                chosen = editing.preset
                values = editing.values
                name = editing.server.name
                return
            }
            choose(starting.flatMap { category in presets.first { $0.category == category } } ?? presets.first ?? chosen)
        }
    }

    /// Client settings as an admin sends them — `client.properties`, librdkafka's — fill the fields at once.
    private var kafkaImport: some View {
        Section {
            HStack {
                Button("Paste Client Settings", systemImage: "doc.on.clipboard") {
                    fillKafka(NSPasteboard.general.string(forType: .string) ?? "")
                }
                Button("From a File…", systemImage: "doc") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.message = String(localized: "A Kafka client's settings: client.properties, consumer.properties…")
                    if panel.runModal() == .OK, let url = panel.url {
                        fillKafka((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                    }
                }
                Spacer()
            }
            if let importNote {
                Text(verbatim: importNote).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Client settings")
        } footer: {
            Text("bootstrap.servers or a line of brokers, security.protocol, sasl.mechanism, sasl.jaas.config with the user and password, certificates and the schema registry.")
        }
    }

    private func fillKafka(_ text: String) {
        guard let parsed = KafkaProperties.parse(text) else {
            importNote = String(localized: "No Kafka settings found: brokers or properties such as security.protocol.")
            return
        }
        values.merge(parsed.values) { _, new in new }
        let labels = chosen.sections.flatMap(\.fields).filter { parsed.values[$0.id] != nil }.map { Self.local($0.label) }
        var note = String(localized: "Filled: \(labels.joined(separator: ", ")).")
        if !parsed.ignored.isEmpty { note += " " + String(localized: "Not used: \(parsed.ignored.joined(separator: ", ")).") }
        importNote = note
    }

    @ViewBuilder private func fieldView(_ field: MCPPreset.Field) -> some View {
        let binding = Binding(get: { values[field.id] ?? field.defaultValue }, set: { values[field.id] = $0 })
        switch field.kind {
        case .text:
            labeled(Self.local(field.label)) { TextField(Self.local(field.label), text: binding, prompt: Text(verbatim: field.placeholder)) }
        case .secret:
            labeled(Self.local(field.label)) { SecureField(Self.local(field.label), text: binding, prompt: Text(verbatim: field.placeholder)) }
        case .toggle:
            Toggle(Self.local(field.label), isOn: Binding(get: { binding.wrappedValue == "true" }, set: { binding.wrappedValue = $0 ? "true" : "false" }))
        }
    }

    /// The catalog's words — summaries, fields, sections — in the user's language where the string catalog has
    /// them: they are data of the Store module, looked up here by their English.
    static func local(_ text: String) -> String { String(localized: String.LocalizationValue(text)) }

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
        // The name is the server's key: its tools reach agents as mcp__<name>__…, its secrets sit in the keychain
        // under it, and pages find their connections by it.
        if takenNames.contains(serverName) { return "Another server of the project has this name: give this one its own, such as \(serverName) \(chosen.id)." }
        if let field = chosen.missing(values).first { return "Fill in \(Self.local(field.label))." }
        return nil
    }

    /// The kubeconfig the server will read: the one typed in, else ~/.kube/config.
    private var kubeconfigTarget: URL {
        let typed = (values["KUBECONFIG"] ?? "").split(separator: ":").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return typed.isEmpty ? KubeConfigImport.defaultTarget : URL(filePath: (typed as NSString).expandingTildeInPath)
    }

    /// Contexts added to the kubeconfig join the allowed ones when the field lists some. A new server with the field
    /// empty takes just them: left empty, it showed every context of the shared ~/.kube/config, and one cluster
    /// added made two appear (the user, 2026-12-15). A server saved with the field empty keeps showing them all.
    private func allow(_ outcome: KubeConfigImport.Outcome) {
        let allowed = (values["KUBE_CONTEXTS_ALLOWED"] ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        guard !allowed.isEmpty || editing == nil else { return }
        let all = allowed + outcome.added.filter { !allowed.contains($0) }
        if !all.isEmpty { values["KUBE_CONTEXTS_ALLOWED"] = all.joined(separator: ", ") }
    }

    private func choose(_ preset: MCPPreset) {
        chosen = preset
        values = prefill[preset.id] ?? [:]
        name = ""
        importNote = nil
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
        case "github", "github-ci", "gitlab": "arrow.triangle.branch"
        case "atlassian": "checklist"
        case "kubernetes", "kubernetes-k8s-mcp": "server.rack"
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
