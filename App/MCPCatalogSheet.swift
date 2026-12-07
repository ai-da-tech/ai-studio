import Store
import StudioArt
import SwiftUI

/// Adding an MCP server from AI Studio's catalog: pick the system, fill in what it asks for.
struct MCPCatalogSheet: View {
    let takenNames: Set<String>
    /// Values a preset starts with, by preset id, such as the Jira account of the project's Jira source.
    var prefill: [String: [String: String]] = [:]
    let finish: (MCPServerConfig?) -> Void
    @State private var chosen = MCPCatalog.presets[0]
    @State private var values: [String: String] = [:]
    @State private var name = ""

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Add MCP Server", subtitle: "Ready-made servers for the systems agents work with")
            Divider()
            HStack(spacing: 0) {
                List(selection: Binding(get: { chosen.id }, set: { id in if let preset = MCPCatalog.presets.first(where: { $0.id == id }) { choose(preset) } })) {
                    ForEach(MCPPreset.Category.allCases, id: \.self) { category in
                        Section(category.title) {
                            ForEach(MCPCatalog.presets.filter { $0.category == category }) { preset in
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
                        TextField("Name", text: $name, prompt: Text(verbatim: chosen.id))
                        if chosen.id == "atlassian" {
                            MCPProgramStatus(setup: .atlassian, purpose: "agents get its Jira and Confluence tools")
                        }
                        if chosen.id == "kubernetes" {
                            MCPProgramStatus(setup: .kubernetes, purpose: "agents get its cluster tools")
                        }
                    }
                    Section {
                        ForEach(chosen.fields) { field in
                            fieldView(field)
                        }
                    } footer: {
                        Text("Passwords and tokens go to the keychain; the project keeps only a reference to them.")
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
        .onAppear {
            #if DEBUG
            // `-StudioMCPPreset atlassian` opens on that preset, for screenshots.
            if let id = UserDefaults.standard.string(forKey: "StudioMCPPreset"), let preset = MCPCatalog.presets.first(where: { $0.id == id }) {
                choose(preset)
                return
            }
            #endif
            choose(chosen)
        }
    }

    @ViewBuilder private func fieldView(_ field: MCPPreset.Field) -> some View {
        let binding = Binding(get: { values[field.id] ?? field.defaultValue }, set: { values[field.id] = $0 })
        switch field.kind {
        case .text:
            TextField(field.label, text: binding, prompt: Text(verbatim: field.placeholder))
        case .secret:
            SecureField(field.label, text: binding, prompt: Text(verbatim: field.placeholder))
        case .toggle:
            Toggle(field.label, isOn: Binding(get: { binding.wrappedValue == "true" }, set: { binding.wrappedValue = $0 ? "true" : "false" }))
        }
    }

    private var serverName: String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? chosen.id : typed
    }

    private var problem: LocalizedStringKey? {
        if takenNames.contains(serverName) { return "The project already has a server with this name." }
        if let field = chosen.missing(values).first { return "Fill in \(field.label)." }
        return nil
    }

    private func choose(_ preset: MCPPreset) {
        chosen = preset
        values = prefill[preset.id] ?? [:]
        name = ""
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
        case "rabbitmq": "tray.2"
        case "s3": "externaldrive"
        default: "cylinder.split.1x2"
        }
    }
}
