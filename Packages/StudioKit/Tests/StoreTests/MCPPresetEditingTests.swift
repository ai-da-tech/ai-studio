import Testing
@testable import Store

@Suite struct MCPPresetEditingTests {
    @Test func everyPresetOpensAgainWithItsValues() {
        let samples: [String: [String: String]] = [
            "kubernetes": ["KUBE_CONTEXTS_ALLOWED": "k2-testing", "KUBE_NAMESPACES_FILTER": "shop", "READ_ONLY_MODE": "true"],
            "kubernetes-k8s-mcp": ["command": "k8s-mcp", "KUBE_CONTEXTS_ALLOWED": "k2-testing", "READ_ONLY_MODE": "true"],
            "atlassian": ["command": "atlassian-mcp", "JIRA": "true", "JIRA_URL": "https://a.atlassian.net", "JIRA_API_TOKEN": "t", "CONFLUENCE": "true", "CONFLUENCE_FROM_JIRA": "true"],
            "mongodb": ["MDB_MCP_CONNECTION_STRING": "mongodb://h/db", "MDB_MCP_READ_ONLY": "false"],
            "rabbitmq": ["url": "https://mq.example.com", "user": "guest", "password": "p@ss", "allow": "true"],
            "vault": ["VAULT_ADDR": "https://v", "VAULT_AUTH_METHOD": ""],
            "gitlab": ["GITLAB_HOST": "gitlab.example.com", "GITLAB_TOKEN": "glpat", "GITLAB_ALLOW_WRITES": "true"],
        ]
        for (id, values) in samples {
            let preset = MCPCatalog.presets.first { $0.id == id }!
            let server = preset.server(named: "k2 - testing", values: values)
            let found = MCPCatalog.preset(of: server)
            #expect(found?.preset.id == id, "\(id)")
            if let found {
                #expect(found.preset.server(named: server.name, values: found.values) == server, "\(id)")
            }
        }
    }

    @Test func handMadeServerHasNoPreset() {
        var server = MCPCatalog.presets.first { $0.id == "gitlab" }!.server(named: "gitlab", values: ["GITLAB_HOST": "gitlab.com", "GITLAB_TOKEN": "x"])
        if case .stdio(let command, let args, var env) = server.transport {
            env["EXTRA"] = "1"
            server.transport = .stdio(command: command, args: args, env: env)
        }
        #expect(MCPCatalog.preset(of: server) == nil)
    }
}
