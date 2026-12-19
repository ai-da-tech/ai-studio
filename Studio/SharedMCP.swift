import Foundation
import Observation
import Secrets
import Store

/// The MCP servers every project's agents get, besides the project's own — VS Code's user `mcp.json` — kept in
/// `AI Studio/mcp.json`. A project's server with the same name is the one it uses.
@MainActor
@Observable
final class SharedMCP {
    static let shared = SharedMCP()

    private(set) var servers: [MCPServerConfig]
    @ObservationIgnored private var listeners: [() -> Void] = []

    private init() {
        servers = SharedMCPServers.load()
    }

    /// Saves them — secrets into the keychain — and hands them to every open project.
    func save(_ edited: [MCPServerConfig]) throws {
        servers = try SharedMCPServers.save(edited, vault: KeychainVault())
        listeners.forEach { $0() }
    }

    /// Called each time they change.
    func listen(_ changed: @escaping () -> Void) {
        listeners.append(changed)
    }

    /// The project's servers with these after them.
    func servers(for project: Project) -> [MCPServerConfig] {
        MCPServerConfig.merged(project.mcpServers, shared: servers)
    }
}

import SwiftUI
import StudioArt

/// Tools → MCP Servers for All Projects: VS Code's user servers, edited as a project's are.
struct SharedMCPSheet: View {
    let done: () -> Void
    @State private var servers = SharedMCP.shared.servers
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    MCPServerList(servers: $servers)
                } header: {
                    Text("MCP Servers for All Projects")
                } footer: {
                    Text("Every project’s agents get these servers’ tools; a project’s own server with the same name is used instead. They are kept in AI Studio’s mcp.json, as VS Code keeps its own, with tokens and passwords in the Keychain.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let problem {
                    Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2)
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([SharedMCPServers.file]) }
                    .disabled(!FileManager.default.fileExists(atPath: SharedMCPServers.file.path(percentEncoded: false)))
                Spacer()
                Button("Cancel", role: .cancel) { done() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try SharedMCP.shared.save(servers)
                        done()
                    } catch {
                        problem = error.localizedDescription
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(servers == SharedMCP.shared.servers)
            }
            .padding(16)
        }
        .frame(width: 640, height: 460)
    }
}
