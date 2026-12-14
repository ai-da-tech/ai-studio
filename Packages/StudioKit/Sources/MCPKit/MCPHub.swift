import AgentKit
import Foundation
import MCP
import Store

/// A project's MCP servers: connects them side by side, keeps each one's status and gives agents their tools.
public actor MCPHub {
    public enum Status: Sendable, Equatable {
        case connecting
        case connected(tools: Int)
        case failed(String)
    }

    private let servers: [MCPServerConfig]
    private let workingDirectory: URL?
    private let oauth: MCPOAuth?
    private var connections: [String: MCPConnection] = [:]

    public init(servers: [MCPServerConfig], workingDirectory: URL?, oauth: MCPOAuth? = nil) {
        self.servers = servers.filter(\.isComplete)
        self.workingDirectory = workingDirectory
        self.oauth = oauth
    }

    /// Connects every server and returns all their tools; `report` hears each server's status as it changes, and
    /// `arrived` the tools so far each time a server is up — one slow server (a sign-in, a program starting) no
    /// longer keeps the others' tools from agents. A server that fails leaves the others working.
    public func connect(report: @escaping @Sendable (String, Status) -> Void,
                        arrived: @escaping @Sendable ([any AgentKit.Tool]) -> Void = { _ in }) async -> [any AgentKit.Tool] {
        let workingDirectory = workingDirectory, oauth = oauth
        var found: [(String, MCPConnection, [MCP.Tool])] = []
        await withTaskGroup(of: (String, MCPConnection?, [MCP.Tool]).self) { group in
            for server in servers {
                group.addTask {
                    report(server.name, .connecting)
                    let connection = MCPConnection(config: server, workingDirectory: workingDirectory, oauth: oauth)
                    do {
                        try await connection.connect()
                        let tools = try await connection.tools()
                        report(server.name, .connected(tools: tools.count))
                        return (server.name, connection, tools)
                    } catch {
                        await connection.stop()
                        report(server.name, .failed(error.localizedDescription))
                        return (server.name, nil, [])
                    }
                }
            }
            for await (server, connection, infos) in group {
                guard let connection else { continue }
                connections[server] = connection
                found.append((server, connection, infos))
                arrived(Self.tools(found))
            }
        }
        return Self.tools(found)
    }

    /// The servers' tools under names unique across them, in the servers' order by name.
    private static func tools(_ found: [(String, MCPConnection, [MCP.Tool])]) -> [any AgentKit.Tool] {
        var tools: [any AgentKit.Tool] = []
        var taken = Set<String>()
        for (server, connection, infos) in found.sorted(by: { $0.0 < $1.0 }) {
            for info in infos {
                var name = MCPTool.name(server: server, tool: info.name)
                // Two tools that clean up to the same name: number the later one.
                var copy = 2
                while taken.contains(name) {
                    name = String(MCPTool.name(server: server, tool: info.name).prefix(60)) + "_\(copy)"
                    copy += 1
                }
                taken.insert(name)
                tools.append(MCPTool(info, server: server, name: name, connection: connection))
            }
        }
        return tools
    }

    /// Stops every server AI Studio started.
    public func stop() async {
        for connection in connections.values { await connection.stop() }
        connections = [:]
    }
}
