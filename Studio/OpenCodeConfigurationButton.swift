import AgentClients
import Secrets
import SwiftUI
import UniformTypeIdentifiers

struct OpenCodeConfigurationButton: View {
    let changed: () -> Void
    @State private var revision = 0
    @State private var exporting = false
    @State private var editing = false
    @State private var text = ""
    @State private var problem: String?
    @State private var saved = false
    @State private var removing = false

    var body: some View {
        Button("Edit OpenCode JSON…") {
            do {
                let value = try KeychainVault().read(OpenCodeConfiguration.account)
                saved = value != nil
                text = value ?? "{\n  \"provider\": {}\n}"
                problem = nil
                editing = true
            } catch { problem = error.localizedDescription }
        }
        .sheet(isPresented: $editing, onDismiss: { text = ""; problem = nil }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("OpenCode JSON on this Mac").font(.headline)
                Text("Use trusted JSON only. Keys are visible here. The configuration is stored in Keychain and applies to new local sessions only.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Import JSON…") { importJSON() }
                    Button("Export JSON…") { exporting = true }
                        .confirmationDialog("The exported file includes all keys in plain text.", isPresented: $exporting, titleVisibility: .visible) {
                            Button("Export with keys…") { exportJSON() }
                        }
                    Spacer()
                    Text(verbatim: "\(text.utf8.count) / 65536 B").font(.caption).foregroundStyle(.secondary)
                }
                MongoPipelineEditor(text: $text, kind: nil)
                    .id(revision)
                    .padding(6)
                    .border(.secondary.opacity(0.35))
                    .onChange(of: text) { problem = nil }
                if let problem { Text(problem).foregroundStyle(.red) }
                HStack {
                    if saved {
                        Button("Remove configuration", role: .destructive) { removing = true }
                            .confirmationDialog("Remove OpenCode JSON from Keychain?", isPresented: $removing) {
                                Button("Remove configuration", role: .destructive) { save(remove: true) }
                            }
                    }
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") { save(remove: false) }.keyboardShortcut("s", modifiers: .command)
                }
            }
            .padding(20)
            .frame(minWidth: 560, idealWidth: 680, minHeight: 420, idealHeight: 500)
        }
        if !editing, let problem { Text(problem).foregroundStyle(.red) }
    }

    private func importJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            text = try OpenCodeConfiguration.readDraft(from: url)
            revision += 1
        }
    }

    private func exportJSON() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "opencode.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform { try OpenCodeConfiguration.export(text, to: url) }
    }

    private func save(remove: Bool) {
        perform {
            if remove {
                try KeychainVault().delete(OpenCodeConfiguration.account)
            } else {
                let value = try OpenCodeConfiguration.validated(text)
                try KeychainVault().save(value, as: OpenCodeConfiguration.account)
            }
            changed()
            editing = false
        }
    }

    private func perform(_ action: () throws -> Void) {
        problem = nil
        do {
            try action()
        } catch let failure as OpenCodeConfiguration.Failure {
            problem = switch failure {
            case .invalidObject: String(localized: "Enter a valid JSON object.")
            case .invalidProvider: String(localized: "Use JSON objects for provider, each provider entry and options.")
            case .truncatedKey: String(localized: "Replace shortened API keys with complete keys.")
            case .tooLarge: String(localized: "OpenCode JSON must fit in 64 KB.")
            }
        } catch { problem = error.localizedDescription }
    }
}
