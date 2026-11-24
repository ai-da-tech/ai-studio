import AgentKit
import Foundation
import MCPKit
import Observation
import Store

/// A project's MCP servers while AI Studio runs: their status for the page and their tools for the agents.
/// Servers connect when the project is opened and again after its servers change.
@MainActor
@Observable
final class ProjectMCP {
    private(set) var statuses: [String: MCPHub.Status] = [:]
    /// Every connected server's tools, as agents get them.
    private(set) var tools: [any AgentKit.Tool] = []
    private var hub: MCPHub?
    private var servers: [MCPServerConfig]
    private var workingDirectory: URL?
    private var connecting: Task<Void, Never>?

    init(servers: [MCPServerConfig], workingDirectory: URL?) {
        self.servers = servers
        self.workingDirectory = workingDirectory
    }

    /// Connects the servers the first time the project is opened.
    func connectIfNeeded() {
        guard hub == nil, !servers.isEmpty else { return }
        reconnect()
    }

    /// Stops the servers and connects them again, as now configured.
    func reconnect() {
        connecting?.cancel()
        let old = hub
        let hub = MCPHub(servers: servers, workingDirectory: workingDirectory)
        self.hub = hub
        tools = []
        statuses = Dictionary(uniqueKeysWithValues: servers.map { ($0.name, MCPHub.Status.connecting) })
        // Statuses arrive from the hub's tasks; they land here only while this hub is still the current one.
        let report: @Sendable (String, MCPHub.Status) -> Void = { [weak self] name, status in
            Task { @MainActor in self?.apply(status, to: name, from: hub) }
        }
        connecting = Task { [weak self] in
            await old?.stop()
            let tools = await hub.connect(report: report)
            guard !Task.isCancelled else { return }
            self?.take(tools, from: hub)
        }
    }

    private func apply(_ status: MCPHub.Status, to server: String, from hub: MCPHub) {
        guard self.hub === hub else { return }
        statuses[server] = status
    }

    private func take(_ tools: [any AgentKit.Tool], from hub: MCPHub) {
        guard self.hub === hub else { return }
        self.tools = tools
    }

    /// Takes the project's servers as edited; running ones restart only when something changed.
    func update(servers: [MCPServerConfig], workingDirectory: URL?) {
        guard servers != self.servers || workingDirectory != self.workingDirectory else { return }
        self.servers = servers
        self.workingDirectory = workingDirectory
        guard hub != nil else { return }
        if servers.isEmpty {
            stop()
        } else {
            reconnect()
        }
    }

    func stop() {
        connecting?.cancel()
        let old = hub
        hub = nil
        tools = []
        statuses = [:]
        Task { await old?.stop() }
    }
}
