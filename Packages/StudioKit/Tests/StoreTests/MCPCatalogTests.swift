import Foundation
import Store
import Testing

private func preset(_ id: String) throws -> MCPPreset {
    try #require(MCPCatalog.presets.first { $0.id == id })
}

@Test func databaseAccessSurvivesEditingAndReopening() throws {
    for (id, key) in [("mongodb", "MDB_MCP_READ_ONLY"), ("postgres", "POSTGRES_READ_ONLY"),
                      ("mysql", "MYSQL_READ_ONLY"), ("mssql", "MSSQL_READ_ONLY"),
                      ("redis", "REDIS_READ_ONLY"), ("clickhouse", "CLICKHOUSE_ALLOW_WRITE_ACCESS")] {
        let form = try preset(id)
        let locked = form.server(named: id, values: [:])
        var fields = try #require(form.values(of: locked))
        let enabled = key.hasSuffix("READ_ONLY") ? "false" : "true"
        fields[key] = enabled
        let writable = form.server(named: id, values: fields)
        #expect(writable != locked)
        let reopened = try #require(form.values(of: writable))
        #expect(reopened[key] == enabled)
        #expect(form.server(named: id, values: reopened) == writable)
    }
}

@Test func theCatalogCoversTheAskedForSystems() {
    #expect(Set(MCPCatalog.presets.map(\.id)) == ["xcode", "github", "github-ci", "gitlab", "figma", "atlassian", "youtrack", "openproject", "redmine", "linear", "kubernetes", "kubernetes-k8s-mcp", "vault", "apm", "prometheus", "grafana", "sentry", "kafka", "rabbitmq", "mongodb", "postgres", "mysql", "mssql", "clickhouse", "redis", "s3"])
    #expect(Set(MCPCatalog.presets.map(\.id)).count == MCPCatalog.presets.count)
}

@Test func figmaIsAIStudiosOwnServerOnAToken() throws {
    let figma = try preset("figma")
    // Figma's own remote server lets in only clients Figma approved: AI Studio's runs on a token.
    #expect(try figma.server(named: "figma", values: ["FIGMA_TOKEN": "figd_x"]).transport
        == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "figma"], env: ["FIGMA_TOKEN": "figd_x"]))
}

@Test func kubernetesIsAIStudiosOwnServer() throws {
    let kubernetes = try preset("kubernetes")
    #expect(kubernetes.needs.isEmpty && kubernetes.missing([:]).isEmpty)
    let server = kubernetes.server(named: "k8s", values: ["KUBECONFIG": "~/.kube/test", "KUBE_CONTEXTS_ALLOWED": "lime-yc-test", "KUBE_NAMESPACES_FILTER": "shop"])
    #expect(server.transport == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "kube"],
                                       env: ["KUBECONFIG": "~/.kube/test", "KUBE_CONTEXTS_ALLOWED": "lime-yc-test", "KUBE_NAMESPACES_FILTER": "shop"]))
    // With nothing filled in it is still a Kubernetes server, for the project's Kubernetes page.
    let bare = kubernetes.server(named: "k8s", values: [:])
    #expect(bare.readsKubernetes && bare.isBuiltin)
    #expect(MCPCatalog.preset(of: bare)?.preset.id == "kubernetes")
    // The page's Allow Changes (READ_ONLY_MODE=false) keeps it the preset's, for editing.
    let changing = kubernetes.server(named: "k8s", values: ["READ_ONLY_MODE": "true"])
    if case .stdio(_, _, let env) = changing.transport { #expect(env["READ_ONLY_MODE"] == "false") } else { Issue.record("not stdio") }
    #expect(MCPCatalog.preset(of: changing)?.values["READ_ONLY_MODE"] == "true")
    // Other built-in servers aren't Kubernetes ones.
    #expect(!(try preset("vault")).server(named: "v", values: ["VAULT_ADDR": "https://v"]).readsKubernetes)
}

@Test func kubernetesRunsK8sMCPReadOnlyUnlessAllowed() throws {
    let kubernetes = try preset("kubernetes-k8s-mcp")
    let readOnly = kubernetes.server(named: "k8s", values: ["command": "k8s-mcp", "KUBE_CONTEXTS_ALLOWED": "lime-yc-test"])
    #expect(readOnly.transport == .stdio(command: "k8s-mcp", args: ["stdio"], env: ["KUBE_CONTEXTS_ALLOWED": "lime-yc-test"]))
    let writable = kubernetes.server(named: "k8s", values: ["command": "k8s-mcp", "READ_ONLY_MODE": "true"])
    if case .stdio(_, _, let env) = writable.transport { #expect(env["READ_ONLY_MODE"] == "false") } else { Issue.record("not stdio") }
    // Servers saved with k8s-mcp stay k8s-mcp's, and Kubernetes ones.
    let saved = MCPServerConfig(name: "k8s", transport: .stdio(command: "k8s-mcp", args: ["stdio"], env: ["KUBE_CONTEXTS_ALLOWED": "lime-yc-test"]))
    #expect(MCPCatalog.preset(of: saved)?.preset.id == "kubernetes-k8s-mcp" && saved.readsKubernetes)
}

@Test func githubUsesTheHostedServerWithTheToken() throws {
    let server = try preset("github").server(named: "github", values: ["token": " github_pat_x "])
    #expect(server.transport == .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer github_pat_x", "X-MCP-Toolsets": MCPCatalog.gitHubToolsets]))
}

@Test func githubIsAskedForActionsBesidesItsDefaults() throws {
    // GitHub's hosted server takes one toolset in the URL (/x/actions) and several in X-MCP-Toolsets: the header keeps
    // context, repos, issues, pull_requests and users, which the default had, and adds actions.
    let toolsets = Set(MCPCatalog.gitHubToolsets.split(separator: ",").map(String.init))
    #expect(toolsets.isSuperset(of: ["context", "repos", "issues", "pull_requests", "users", "actions"]))
    guard case .http(let url, let headers) = MCPCatalog.gitHubServer(tokenAccount: "github-token").transport else { Issue.record("not http"); return }
    #expect(url == "https://api.githubcopilot.com/mcp/")
    #expect(headers["Authorization"] == "Bearer keychain:github-token" && headers["X-MCP-Toolsets"] == MCPCatalog.gitHubToolsets)
    // The toolsets aren't a secret: the token's reference is the only thing kept in the keychain.
    #expect(!MCPSecrets.isSecret(name: "X-MCP-Toolsets", value: MCPCatalog.gitHubToolsets))
    #expect(MCPCatalog.preset(of: MCPCatalog.gitHubServer(tokenAccount: "x")) == nil)
}

@Test func gitHubActionsIsAIStudiosOwnServerAndNeedsNothing() throws {
    let preset = try preset("github-ci")
    #expect(preset.missing([:]).isEmpty)
    // Nothing given: the project's repository, signed in with AI Studio's GitHub token or git's.
    #expect(preset.server(named: "github-ci", values: [:]).transport == MCPCatalog.gitHubActionsServer().transport)
    let writable = preset.server(named: "ci", values: ["GITHUB_ALLOW_WRITES": "true"])
    #expect(MCPCatalog.preset(of: writable)?.values["GITHUB_ALLOW_WRITES"] == "true")
    let enterprise = preset.server(named: "ci", values: ["GITHUB_TOKEN": "ghp_x", "GITHUB_API_URL": "https://ghe.acme.com/api/v3", "GITHUB_REPOSITORY": "o/app"])
    #expect(enterprise.transport == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "github"],
                                           env: ["GITHUB_TOKEN": "ghp_x", "GITHUB_API_URL": "https://ghe.acme.com/api/v3", "GITHUB_REPOSITORY": "o/app"]))
    #expect(MCPCatalog.isGitHubActionsServer(enterprise) && MCPCatalog.isGitHubActionsServer(MCPCatalog.gitHubActionsServer()))
    // Beside GitHub's hosted server, not taken for it, and opened for editing as the preset it came from.
    #expect(!MCPCatalog.isGitHubServer(MCPCatalog.gitHubActionsServer()) && !MCPCatalog.isGitHubActionsServer(MCPCatalog.gitHubServer(tokenAccount: "github-token")))
    #expect(MCPCatalog.preset(of: MCPCatalog.gitHubActionsServer())?.preset.id == "github-ci")
    #expect(MCPCatalog.preset(of: enterprise)?.values["GITHUB_REPOSITORY"] == "o/app")
}

@Test func aGitHubServerSavedBeforeActionsIsAskedForThemWhenItConnects() {
    let saved = MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer x"]))
    let expected = MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer x", "X-MCP-Toolsets": MCPCatalog.gitHubToolsets]))
    #expect(MCPCatalog.completingGitHub(saved) == expected)
    // However it was named, with or without the slash, over SSE too, and read-only by its path.
    let named = MCPServerConfig(name: "gh", transport: .http(url: "https://api.githubcopilot.com/mcp", headers: [:]))
    #expect(MCPCatalog.completingGitHub(named).transport == .http(url: "https://api.githubcopilot.com/mcp", headers: ["X-MCP-Toolsets": MCPCatalog.gitHubToolsets]))
    let events = MCPServerConfig(name: "gh", transport: .sse(url: "https://api.githubcopilot.com/mcp/", headers: [:]))
    #expect(MCPCatalog.completingGitHub(events).transport == .sse(url: "https://api.githubcopilot.com/mcp/", headers: ["X-MCP-Toolsets": MCPCatalog.gitHubToolsets]))
    let readOnly = MCPServerConfig(name: "gh", transport: .http(url: "https://api.githubcopilot.com/mcp/readonly", headers: [:]))
    #expect(MCPCatalog.completingGitHub(readOnly) != readOnly)
    // Already asked for: idempotent.
    #expect(MCPCatalog.completingGitHub(expected) == expected)
}

@Test func aGitHubServerWithItsOwnToolsetsIsLeftAlone() {
    let own: [MCPServerConfig] = [
        MCPServerConfig(name: "a", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["x-mcp-toolsets": "repos"])),
        MCPServerConfig(name: "b", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["X-MCP-Tools": "get_me"])),
        MCPServerConfig(name: "c", transport: .http(url: "https://api.githubcopilot.com/mcp/x/repos", headers: [:])),
        MCPServerConfig(name: "d", transport: .http(url: "https://api.githubcopilot.com/mcp/x/all/", headers: [:])),
        MCPServerConfig(name: "e", transport: .http(url: "https://example.com/mcp/", headers: [:])),
        MCPServerConfig(name: "f", transport: .http(url: "https://api.githubcopilot.com.evil.test/mcp/", headers: [:])),
        MCPServerConfig(name: "g", transport: .stdio(command: "github-mcp-server", args: ["stdio"], env: [:])),
    ]
    for server in own { #expect(MCPCatalog.completingGitHub(server) == server, "\(server.name)") }
}

@Test func databasesRunBuiltInWithToolboxsVariables() throws {
    let postgres = try preset("postgres")
    #expect(postgres.missing(["POSTGRES_DATABASE": "app"]).map(\.id) == ["POSTGRES_USER", "POSTGRES_PASSWORD"])
    let server = postgres.server(named: "db", values: ["POSTGRES_DATABASE": "app", "POSTGRES_USER": "me", "POSTGRES_PASSWORD": "pw"])
    #expect(server.transport == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"], env: [
        "POSTGRES_HOST": "localhost", "POSTGRES_PORT": "5432", "POSTGRES_DATABASE": "app", "POSTGRES_USER": "me", "POSTGRES_PASSWORD": "pw",
        "POSTGRES_READ_ONLY": "true",
    ]))
    if case .stdio(_, _, let env) = try preset("mssql").server(named: "x", values: ["MSSQL_READ_ONLY": "false"]).transport {
        #expect(env["MSSQL_HOST"] == "localhost" && env["MSSQL_READ_ONLY"] == nil)
    }
}

@Test func togglesSetTheirValueOnlyWhenOn() throws {
    let mongo = try preset("mongodb")
    guard case .stdio(_, _, let readOnly) = mongo.server(named: "m", values: ["MDB_MCP_CONNECTION_STRING": "mongodb://h"]).transport,
          case .stdio(_, _, let writable) = mongo.server(named: "m", values: ["MDB_MCP_CONNECTION_STRING": "mongodb://h", "MDB_MCP_READ_ONLY": "false"]).transport
    else { Issue.record("MongoDB runs over stdio"); return }
    #expect(readOnly["MDB_MCP_READ_ONLY"] == "true")
    #expect(writable["MDB_MCP_READ_ONLY"] == nil)
}

@Test func atlassianConnectsJiraAndConfluenceApart() throws {
    let atlassian = try preset("atlassian")
    let jira = ["JIRA_URL": "https://x.atlassian.net", "JIRA_USERNAME": "me", "JIRA_API_TOKEN": "t"]
    let confluence = ["CONFLUENCE_URL": "https://wiki.example.com", "CONFLUENCE_USERNAME": "you", "CONFLUENCE_API_TOKEN": "c"]
    func env(_ values: [String: String]) -> [String: String] {
        guard case .stdio(_, _, let env) = atlassian.server(named: "atlassian", values: values).transport else { return [:] }
        return env
    }
    // Both, Confluence on Jira's account: its own fields left out, filled in from Jira as the server starts.
    #expect(env(jira.merging(confluence) { $1 }) == jira.merging(["CONFLUENCE_FROM_JIRA": "true"]) { $1 })
    // Both, Confluence on its own account.
    #expect(env(jira.merging(confluence) { $1 }.merging(["CONFLUENCE_FROM_JIRA": "false"]) { $1 }) == jira.merging(confluence) { $1 }.merging(["CONFLUENCE_FROM_JIRA": "false"]) { $1 })
    // Jira only.
    #expect(env(jira.merging(["CONFLUENCE": "false"]) { $1 }) == jira.merging(["CONFLUENCE_FROM_JIRA": "false"]) { $1 })
    // Confluence only: its own fields, whatever "same as Jira" says.
    #expect(env(jira.merging(confluence) { $1 }.merging(["JIRA": "false"]) { $1 }) == confluence.merging(["CONFLUENCE_FROM_JIRA": "false"]) { $1 })

    // What shows and what's asked for follows the toggles.
    let ownURL = try #require(atlassian.fields.first { $0.id == "CONFLUENCE_URL" })
    #expect(!atlassian.shows(ownURL, [:]))
    #expect(atlassian.shows(ownURL, ["CONFLUENCE_FROM_JIRA": "false"]))
    #expect(atlassian.shows(ownURL, ["JIRA": "false"]))
    #expect(!atlassian.shows(ownURL, ["JIRA": "false", "CONFLUENCE": "false"]))
    #expect(atlassian.missing(jira).isEmpty)
    #expect(atlassian.missing(["JIRA": "false"]).map(\.id) == ["CONFLUENCE_URL", "CONFLUENCE_API_TOKEN"])
    #expect(atlassian.missing(["CONFLUENCE": "false"]).map(\.id) == ["JIRA_URL", "JIRA_API_TOKEN"])
    #expect(atlassian.sections.map(\.title) == [nil, "Jira", "Confluence"])
}

@Test func clickhouseStaysReadOnlyAndSecureByDefault() throws {
    guard case .stdio(let command, _, let env) = try preset("clickhouse").server(named: "ch", values: ["CLICKHOUSE_HOST": "ch.local"]).transport else {
        Issue.record("ClickHouse runs over stdio"); return
    }
    #expect(command == MCPServerConfig.builtinCommand)
    #expect(env["CLICKHOUSE_SECURE"] == "true")
    #expect(env["CLICKHOUSE_ALLOW_WRITE_ACCESS"] == nil)
}

@Test func rabbitmqGetsTheEscapedCredentialsInItsURLAndChangesOnlyWhenAllowed() throws {
    let preset = try #require(MCPCatalog.presets.first { $0.id == "rabbitmq" })
    let server = preset.server(named: "mq", values: ["url": "https://mq.example.com", "user": "ops", "password": "p@ss/word"])
    #expect(server.transport == .stdio(command: "uvx", args: ["amq-mcp-server-rabbitmq@latest", "--v4"], env: ["RABBITMQ_MANAGEMENT_ENDPOINT": "https://ops:p%40ss%2Fword@mq.example.com"]))
    let writing = preset.server(named: "mq", values: ["url": "http://localhost:15672", "user": "guest", "password": "guest", "allow": "true"])
    guard case .stdio(_, let args, _) = writing.transport else { Issue.record("not stdio"); return }
    #expect(args.last == "--allow-mutative-tools")
}

@Test func kafkaRunsAIStudiosOwnServer() throws {
    let preset = try #require(MCPCatalog.presets.first { $0.id == "kafka" })
    let server = preset.server(named: "kafka", values: ["BOOTSTRAP_SERVERS": "b:9092", "KAFKA_API_KEY": "k", "KAFKA_API_SECRET": "s"])
    #expect(server.transport == .stdio(command: "ai-studio", args: ["mcp", "kafka"], env: ["BOOTSTRAP_SERVERS": "b:9092", "KAFKA_API_KEY": "k", "KAFKA_API_SECRET": "s"]))
    #expect(server.isBuiltin)
    #expect(server.resolvingBuiltin(executable: "/Applications/AIStudio.app/Contents/MacOS/AIStudio").transport
        == .stdio(command: "/Applications/AIStudio.app/Contents/MacOS/AIStudio", args: ["mcp", "kafka"], env: ["BOOTSTRAP_SERVERS": "b:9092", "KAFKA_API_KEY": "k", "KAFKA_API_SECRET": "s"]))
    let writing = preset.server(named: "kafka", values: ["BOOTSTRAP_SERVERS": "b:9092", "KAFKA_ALLOW_WRITES": "true"])
    guard case .stdio(_, _, let env) = writing.transport else { Issue.record("not stdio"); return }
    #expect(env["KAFKA_ALLOW_WRITES"] == "true")
}

@Test func xcodeGoesThroughApplesBridge() {
    let preset = MCPCatalog.presets.first { $0.id == "xcode" }!
    #expect(preset.fields.isEmpty)
    #expect(preset.server(named: "Xcode", values: [:]).transport == .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:]))
}

@Test func serversOnceRunWithNpxRunBuiltIn() {
    let toolbox = MCPServerConfig(name: "pg", transport: .stdio(command: "npx", args: ["-y", "@toolbox-sdk/server", "--prebuilt=postgres", "--stdio"],
                                                                env: ["POSTGRES_HOST": "db"]))
    #expect(toolbox.resolvingBuiltin(executable: "/A/AIStudio").transport == .stdio(command: "/A/AIStudio", args: ["mcp", "sql"], env: ["POSTGRES_HOST": "db"]))
    let mongo = MCPServerConfig(name: "m", transport: .stdio(command: "/opt/homebrew/bin/npx", args: ["-y", "mongodb-mcp-server@latest"], env: ["MDB_MCP_CONNECTION_STRING": "x"]))
    #expect(mongo.resolvingBuiltin(executable: "/A/AIStudio").transport == .stdio(command: "/A/AIStudio", args: ["mcp", "mongodb"], env: ["MDB_MCP_CONNECTION_STRING": "x"]))
    let bigquery = MCPServerConfig(name: "bq", transport: .stdio(command: "npx", args: ["-y", "@toolbox-sdk/server", "--prebuilt=bigquery"], env: [:]))
    #expect(bigquery.builtinReplacement == nil)
    let clickhouse = MCPServerConfig(name: "ch", transport: .stdio(command: "uv", args: ["run", "--with", "mcp-clickhouse", "--python", "3.12", "mcp-clickhouse"], env: ["CLICKHOUSE_HOST": "h"]))
    #expect(clickhouse.builtinReplacement?.transport == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"], env: ["CLICKHOUSE_HOST": "h"]))
    let redis = MCPServerConfig(name: "r", transport: .stdio(command: "/opt/homebrew/bin/uvx", args: ["--from", "redis-mcp-server@latest", "redis-mcp-server"], env: [:]))
    #expect(redis.builtinReplacement?.transport == .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "redis"], env: [:]))
    let rabbit = MCPServerConfig(name: "q", transport: .stdio(command: "uvx", args: ["amq-mcp-server-rabbitmq@latest"], env: [:]))
    #expect(rabbit.builtinReplacement == nil)
    let gitlab = MCPServerConfig(name: "gl", transport: .stdio(command: "npx", args: ["-y", "mcp-remote", "https://gitlab.example.com/api/v4/mcp"], env: [:]))
    #expect(gitlab.builtinReplacement?.transport == .http(url: "https://gitlab.example.com/api/v4/mcp", headers: [:]))
}

@Test func atlassianCloudConfluenceFollowsJira() {
    let jiraOnly = MCPServerConfig(name: "atlassian", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: [
        "JIRA_URL": "https://team.atlassian.net/", "JIRA_USERNAME": "me@example.com", "JIRA_API_TOKEN": "t0k",
        "CONFLUENCE_URL": " ",
    ]))
    guard case .stdio(_, _, let env) = MCPCatalog.completingAtlassian(jiraOnly).transport else { Issue.record("not stdio"); return }
    #expect(env["CONFLUENCE_URL"] == "https://team.atlassian.net/wiki")
    #expect(env["CONFLUENCE_USERNAME"] == "me@example.com")
    #expect(env["CONFLUENCE_API_TOKEN"] == "t0k")

    // Confluence given, a Jira not on Atlassian Cloud, or no Jira token: left as it is.
    let both = MCPServerConfig(name: "a", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: [
        "JIRA_URL": "https://team.atlassian.net", "JIRA_API_TOKEN": "t0k", "CONFLUENCE_URL": "https://other.atlassian.net/wiki", "CONFLUENCE_API_TOKEN": "c",
    ]))
    #expect(MCPCatalog.completingAtlassian(both) == both)
    let server = MCPServerConfig(name: "a", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: ["JIRA_URL": "https://jira.example.com", "JIRA_API_TOKEN": "t0k"]))
    #expect(MCPCatalog.completingAtlassian(server) == server)
    let noToken = MCPServerConfig(name: "a", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: ["JIRA_URL": "https://team.atlassian.net"]))
    #expect(MCPCatalog.completingAtlassian(noToken) == noToken)
    let turnedOff = MCPServerConfig(name: "a", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: [
        "JIRA_URL": "https://team.atlassian.net", "JIRA_API_TOKEN": "t0k", "CONFLUENCE_FROM_JIRA": "false",
    ]))
    #expect(MCPCatalog.completingAtlassian(turnedOff) == turnedOff)
}
