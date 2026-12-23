import Foundation

/// MCP servers AI Studio offers ready to add: for each, how it runs and what it asks the user for. Commands and
/// variable names follow each server's own README (read 2026-11-23).
public struct MCPPreset: Identifiable, Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case code, design, work, infrastructure, streaming, databases, storage
    }

    /// Something the user fills in when adding the server.
    public struct Field: Identifiable, Sendable {
        public enum Kind: Sendable {
            case text
            /// A password or token; shown hidden.
            case secret
            /// On or off; `value` is used when on.
            case toggle(value: String)
        }

        public let id: String
        public let label: String
        public let kind: Kind
        public let placeholder: String
        public let defaultValue: String
        public let isRequired: Bool
        /// The group of the form it shows in, such as one product of several; nil for the server's own settings.
        public let section: String?
        /// The toggles that must be on (true) or off (false) for it to show.
        public let shownWhen: [String: Bool]

        public init(_ id: String, _ label: String, kind: Kind = .text, placeholder: String = "", default defaultValue: String = "", required: Bool = false,
                    section: String? = nil, shownWhen: [String: Bool] = [:]) {
            self.id = id
            self.label = label
            self.kind = kind
            self.placeholder = placeholder
            self.defaultValue = defaultValue
            self.isRequired = required
            self.section = section
            self.shownWhen = shownWhen
        }
    }

    public let id: String
    public let name: String
    public let summary: String
    public let category: Category
    /// What must be installed for the server to start, such as Node.js for `npx`.
    public let needs: String
    public let docs: URL
    public let fields: [Field]
    let build: @Sendable ([String: String]) -> MCPTransport

    /// The server's config with the user's values; empty optional fields are left out.
    public func server(named name: String, values: [String: String]) -> MCPServerConfig {
        var filled: [String: String] = [:]
        for field in fields {
            let value = (values[field.id] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
            switch field.kind {
            case .toggle(let on): if value == "true" { filled[field.id] = on }
            case .text, .secret: if !value.isEmpty { filled[field.id] = value }
            }
        }
        return MCPServerConfig(name: name, transport: build(filled))
    }

    /// The required fields still empty.
    public func missing(_ values: [String: String]) -> [Field] {
        fields.filter { field in
            field.isRequired && shows(field, values) && (values[field.id] ?? field.defaultValue).trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// Whether the field shows with these values: the toggles it depends on are as it needs them. A toggle that
    /// doesn't show itself counts as off.
    public func shows(_ field: Field, _ values: [String: String]) -> Bool {
        field.shownWhen.allSatisfy { id, on in isOn(id, values) == on }
    }

    private func isOn(_ id: String, _ values: [String: String]) -> Bool {
        guard let toggle = fields.first(where: { $0.id == id }) else { return values[id] == "true" }
        return shows(toggle, values) && (values[id] ?? toggle.defaultValue) == "true"
    }

    /// The fields in their groups, in order: the server's own first, then each section as it first comes.
    public var sections: [(title: String?, fields: [Field])] {
        var order: [String?] = []
        for field in fields where !order.contains(field.section) { order.append(field.section) }
        return order.map { title in (title, fields.filter { $0.section == title }) }
    }
}

extension MCPPreset {
    /// The form's values a server made from this preset was made with, so it opens for editing as it was added;
    /// nil when it wasn't made from it, or was changed by hand past what the form can show.
    public func values(of server: MCPServerConfig) -> [String: String]? {
        guard case .stdio(let command, _, let env) = server.transport else { return nil }
        var values: [String: String] = [:]
        for field in fields {
            switch field.kind {
            case .toggle(let on):
                // Absent is off, and an empty field empty: the form's defaults are for new servers only.
                values[field.id] = env[field.id] == on ? "true" : "false"
            case .text, .secret:
                values[field.id] = field.id == "command" ? command : env[field.id] ?? ""
            }
        }
        switch id {
        case "atlassian":
            values["JIRA"] = env["JIRA_URL"] != nil ? "true" : "false"
            let fromJira = env["CONFLUENCE_FROM_JIRA"] == "true"
            values["CONFLUENCE"] = fromJira || env["CONFLUENCE_URL"] != nil ? "true" : "false"
            values["CONFLUENCE_FROM_JIRA"] = fromJira ? "true" : "false"
        case "rabbitmq":
            guard case .stdio(_, let args, _) = server.transport,
                  var url = URLComponents(string: env["RABBITMQ_MANAGEMENT_ENDPOINT"] ?? "") else { return nil }
            values["user"] = url.user
            values["password"] = url.password
            url.user = nil
            url.password = nil
            values["url"] = url.string
            values["allow"] = args.contains("--allow-mutative-tools") ? "true" : "false"
        default: break
        }
        // Only when the form gives the very same server back: nothing set by hand is lost by saving it.
        return self.server(named: server.name, values: values).transport == server.transport ? values : nil
    }
}

public enum MCPCatalog {
    /// The preset a server was added from, with the form's values, for editing it the way it was added.
    public static func preset(of server: MCPServerConfig) -> (preset: MCPPreset, values: [String: String])? {
        for preset in presets {
            if let values = preset.values(of: server) { return (preset, values) }
        }
        return nil
    }

    public static let presets: [MCPPreset] = [xcode, github, githubActions, gitlab, figma, atlassian, youtrack, openproject, redmine, linear, kubernetes, kubernetesK8sMCP, vault, apm, prometheus, grafana, sentry, kafka, rabbitmq, mongodb, postgres, mysql, sqlServer, clickhouse, redis, s3]

    /// Environment variables from fields whose ids are the variable names.
    private static func environment(_ values: [String: String], _ names: [String]) -> [String: String] {
        names.reduce(into: [:]) { env, name in if let value = values[name] { env[name] = value } }
    }

    /// The server as it starts, with Confluence filled in from Jira when only Jira was given on Atlassian Cloud and
    /// `CONFLUENCE_FROM_JIRA` isn't `false`:
    /// there Confluence is the same site under `/wiki` and takes the same account and API token, and
    /// atlassian-mcp would otherwise answer every Confluence call with "Confluence is not configured".
    public static func completingAtlassian(_ server: MCPServerConfig) -> MCPServerConfig {
        guard case .stdio(let command, let args, var env) = server.transport else { return server }
        func value(_ name: String) -> String? {
            env[name].map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        // Turned off in the catalog — Confluence not wanted, or its own site and token.
        guard value("CONFLUENCE_FROM_JIRA")?.lowercased() != "false" else { return server }
        guard value("CONFLUENCE_URL") == nil, value("CONFLUENCE_API_TOKEN") == nil,
              let jira = value("JIRA_URL"), let token = value("JIRA_API_TOKEN"),
              var site = URLComponents(string: jira), let host = site.host?.lowercased(), host.hasSuffix(".atlassian.net")
        else { return server }
        site.path = "/wiki"
        site.query = nil
        site.fragment = nil
        guard let wiki = site.string else { return server }
        env["CONFLUENCE_URL"] = wiki
        env["CONFLUENCE_API_TOKEN"] = token
        if value("CONFLUENCE_USERNAME") == nil, let user = value("JIRA_USERNAME") { env["CONFLUENCE_USERNAME"] = user }
        var server = server
        server.transport = .stdio(command: command, args: args, env: env)
        return server
    }

    static let xcode = MCPPreset(
        id: "xcode", name: "Xcode",
        summary: "The open Xcode's own tools through Apple's bridge: build and test its project, read the build log and issues, render SwiftUI previews, search Apple's documentation. Xcode must be open; an agent's first call opens the project there (XcodeOpenWorkspace), and Xcode asks you once to let AI Studio in, with that project's folder. Reading the project, its log and the documentation doesn't ask; building, running, testing and editing do. The bridge runs only while agents call its tools — with Xcode's hammer in the menu bar — and stops a minute after the last call or when they are done.",
        category: .code, needs: "Xcode 26.3 or newer", docs: URL(string: "https://developer.apple.com/xcode/")!,
        fields: []
    ) { _ in
        .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:])
    }

    static let github = MCPPreset(
        id: "github", name: "GitHub", summary: "Repositories, issues, pull requests, releases and Actions — workflow runs, jobs and failed-job logs — through GitHub’s hosted server. Starting, re-running or cancelling a run asks first.",
        category: .code, needs: "", docs: URL(string: "https://github.com/github/github-mcp-server")!,
        fields: [.init("token", "Personal access token", kind: .secret, placeholder: "github_pat_…", required: true)]
    ) { values in
        .http(url: gitHubURL, headers: ["Authorization": "Bearer \(values["token"] ?? "")", toolsetsHeader: gitHubToolsets])
    }

    static let gitHubURL = "https://api.githubcopilot.com/mcp/"
    static let toolsetsHeader = "X-MCP-Toolsets"

    /// What GitHub's hosted server is asked for: its defaults (`context`, `repos`, `issues`, `pull_requests`, `users`
    /// — named too, in case `default` isn't read on the remote server, which ignores names it doesn't know) and
    /// `actions`, which isn't among them: workflow runs, jobs, their logs and artifacts, and triggering, re-running
    /// and cancelling a run. Without it an agent saw releases but not whether their build passed or why a run failed.
    /// By the `X-MCP-Toolsets` header: a URL path (`/x/actions`) takes one toolset only and drops the others.
    public static let gitHubToolsets = "default,context,repos,issues,pull_requests,users,actions"

    /// GitHub's hosted server with the token AI Studio keeps for GitHub (Settings → Task Sources), by reference:
    /// added by itself to a project whose repository is on GitHub.
    public static func gitHubServer(tokenAccount: String) -> MCPServerConfig {
        MCPServerConfig(name: "github", transport: .http(url: gitHubURL, headers: ["Authorization": "Bearer keychain:\(tokenAccount)", toolsetsHeader: gitHubToolsets]))
    }

    /// GitHub's hosted server as it connects: one saved before Actions came in — default URL, no toolsets chosen —
    /// is asked for `gitHubToolsets` too, so projects already set up get the Actions tools without being edited. A
    /// server the user pointed at a toolset themselves — an `X-MCP-Toolsets` or `X-MCP-Tools` header, or a
    /// `/x/<toolset>` path — and any other server is left as it is.
    public static func completingGitHub(_ server: MCPServerConfig) -> MCPServerConfig {
        func completed(_ url: String, _ headers: [String: String]) -> [String: String]? {
            guard let parts = URLComponents(string: url), parts.host?.lowercased() == "api.githubcopilot.com" else { return nil }
            var path = parts.path
            while path.hasSuffix("/") { path.removeLast() }
            guard path == "/mcp" || path == "/mcp/readonly" else { return nil }
            let chosen = headers.keys.contains { ["x-mcp-toolsets", "x-mcp-tools"].contains($0.lowercased()) }
            guard !chosen else { return nil }
            return headers.merging([toolsetsHeader: gitHubToolsets]) { old, _ in old }
        }
        var server = server
        switch server.transport {
        case .http(let url, let headers):
            guard let headers = completed(url, headers) else { return server }
            server.transport = .http(url: url, headers: headers)
        case .sse(let url, let headers):
            guard let headers = completed(url, headers) else { return server }
            server.transport = .sse(url: url, headers: headers)
        case .stdio:
            break
        }
        return server
    }

    /// Whether a server is GitHub's hosted one, however it was named.
    public static func isGitHubServer(_ server: MCPServerConfig) -> Bool {
        switch server.transport {
        case .http(let url, _), .sse(let url, _): url.contains("api.githubcopilot.com")
        case .stdio(let command, let args, _): (([command] + args).joined(separator: " ")).contains("github-mcp-server")
        }
    }

    /// Whether `git remote -v` names a repository on GitHub.
    public static func remotesAreOnGitHub(_ output: String) -> Bool {
        output.split(separator: "\n").contains { line in line.contains("github.com:") || line.contains("github.com/") }
    }

    static let githubActions = MCPPreset(
        id: "github-ci", name: "GitHub Actions",
        summary: "Workflow runs and checks with AI Studio’s own server — nothing to install: how a branch, commit or pull request stands, a period’s failed jobs grouped with their failed steps and log tails, flaky jobs, the slowest workflows and jobs, the success rate against the period before, and releases with their build. Signs in with AI Studio’s GitHub token or git’s when no token is given. Creating and approving pull requests require Pull requests write access.",
        category: .code, needs: "", docs: URL(string: "https://docs.github.com/en/rest/actions")!,
        fields: [
            // All may stay empty: the repository is then the project's on GitHub, the token AI Studio's or git's.
            .init("GITHUB_TOKEN", "Access token", kind: .secret, placeholder: "github_pat_… with Actions and Contents read; or AI Studio’s or git’s"),
            .init("GITHUB_ALLOW_WRITES", "Allow GitHub writes, including pull requests and workflow runs", kind: .toggle(value: "true")),
            .init("GITHUB_REPOSITORY", "Repository", placeholder: "owner/name — the project’s own when empty"),
            .init("GITHUB_API_URL", "API address", placeholder: "https://github.example.com/api/v3 for GitHub Enterprise; github.com when empty"),
        ] + caFields("GITHUB")
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "github"],
               env: environment(values, ["GITHUB_TOKEN", "GITHUB_REPOSITORY", "GITHUB_API_URL", "GITHUB_ALLOW_WRITES", "GITHUB_CA_SHA256", "GITHUB_CA_FILE", "GITHUB_SKIP_VERIFY"]))
    }

    /// AI Studio's own GitHub Actions server as it is added by itself beside GitHub's hosted one: no settings — the
    /// project's repository, signed in with AI Studio's GitHub token, which the server reads from the keychain itself.
    public static func gitHubActionsServer() -> MCPServerConfig {
        MCPServerConfig(name: "github-ci", transport: .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "github"], env: [:]))
    }

    /// Whether a server is AI Studio's own GitHub Actions server, however it was named.
    public static func isGitHubActionsServer(_ server: MCPServerConfig) -> Bool {
        guard case .stdio(let command, let args, _) = server.transport else { return false }
        return command == MCPServerConfig.builtinCommand && args == ["mcp", "github"]
    }

    static let figma = MCPPreset(
        id: "figma", name: "Figma",
        summary: "Frames as outlines of their layers — sizes, auto layout, colours, texts and fonts, components — pictures of them to look at, comments, and layers found by their words, with AI Studio’s own Figma server over Figma’s API: nothing to install, any seat. Give agents a link to a frame. Read only.",
        category: .design, needs: "", docs: URL(string: "https://developers.figma.com/docs/rest-api/authentication/")!,
        fields: [
            .init("FIGMA_TOKEN", "Personal access token", kind: .secret, placeholder: "figd_… — Figma → Settings → Security, with File content and Comments read"),
            // Or the user's own OAuth app (figma.com/developers/apps), signed in through the browser.
            .init("FIGMA_CLIENT_ID", "Client ID", placeholder: "of your app at figma.com/developers/apps", section: "Or sign in with your own OAuth app"),
            .init("FIGMA_CLIENT_SECRET", "Client secret", kind: .secret, placeholder: "shown once when the app is made", section: "Or sign in with your own OAuth app"),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "figma"], env: environment(values, ["FIGMA_TOKEN", "FIGMA_CLIENT_ID", "FIGMA_CLIENT_SECRET"]))
    }

    static let gitlab = MCPPreset(
        id: "gitlab", name: "GitLab",
        summary: "Projects, issues, merge requests with diffs and comments, pipelines and jobs with why they failed and their log tails, a period’s CI errors with flaky jobs marked, the slowest jobs and the success rate against the period before, releases and deployments with AI Studio’s own GitLab server — nothing to install. Works with gitlab.com and self-managed GitLab. Creating issues and merge requests, commenting and approving merge requests require write access.",
        category: .code, needs: "", docs: URL(string: "https://docs.gitlab.com/user/profile/personal_access_tokens/")!,
        fields: [
            // Both may stay empty: the host is then the one the project's repositories are on, and the server signs in
            // as git does there (the user, 2026-12-16: git worked, a token set for gitlab.com didn't).
            .init("GITLAB_HOST", "GitLab host", placeholder: "the project’s repositories’ host, or gitlab.com"),
            .init("GITLAB_TOKEN", "Access token", kind: .secret, placeholder: "glpat-… with read_api (api for writes); or git’s own sign-in"),
            .init("GITLAB_ALLOW_WRITES", "Allow GitLab writes, including issues, merge requests and CI jobs", kind: .toggle(value: "true")),
        ] + caFields("GITLAB")
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "gitlab"],
               env: environment(values, ["GITLAB_HOST", "GITLAB_TOKEN", "GITLAB_ALLOW_WRITES", "GITLAB_CA_SHA256", "GITLAB_CA_FILE", "GITLAB_SKIP_VERIFY"]))
    }

    static let atlassian = MCPPreset(
        id: "atlassian", name: "Atlassian",
        summary: "Jira and Confluence with atlassian-mcp: 43 read-only tools, plus Jira comments and status changes when allowed. Turn on Jira, Confluence or both; on Atlassian Cloud, Confluence can use Jira’s site and token.",
        category: .work, needs: "atlassian-mcp", docs: URL(string: "https://github.com/rtmo0/mcp-atlassian")!,
        fields: [
            .init("command", "atlassian-mcp binary", placeholder: "~/.cargo/bin/atlassian-mcp", default: "atlassian-mcp", required: true),
            .init("JIRA", "Connect Jira", kind: .toggle(value: "true"), default: "true", section: "Jira"),
            .init("JIRA_URL", "Jira URL", placeholder: "https://site.atlassian.net", required: true, section: "Jira", shownWhen: ["JIRA": true]),
            .init("JIRA_USERNAME", "Jira user", placeholder: "you@example.com", section: "Jira", shownWhen: ["JIRA": true]),
            .init("JIRA_API_TOKEN", "Jira API token", kind: .secret, required: true, section: "Jira", shownWhen: ["JIRA": true]),
            .init("READ_ONLY_MODE", "Allow Jira comments, status changes and reassigning", kind: .toggle(value: "false"), section: "Jira", shownWhen: ["JIRA": true]),
            .init("CONFLUENCE", "Connect Confluence", kind: .toggle(value: "true"), default: "true", section: "Confluence"),
            .init("CONFLUENCE_FROM_JIRA", "Same site, user and token as Jira (Atlassian Cloud)", kind: .toggle(value: "true"), default: "true",
                  section: "Confluence", shownWhen: ["CONFLUENCE": true, "JIRA": true]),
            .init("CONFLUENCE_URL", "Confluence URL", placeholder: "https://site.atlassian.net/wiki", required: true,
                  section: "Confluence", shownWhen: ["CONFLUENCE": true, "CONFLUENCE_FROM_JIRA": false]),
            .init("CONFLUENCE_USERNAME", "Confluence user", placeholder: "you@example.com",
                  section: "Confluence", shownWhen: ["CONFLUENCE": true, "CONFLUENCE_FROM_JIRA": false]),
            .init("CONFLUENCE_API_TOKEN", "Confluence API token", kind: .secret, required: true,
                  section: "Confluence", shownWhen: ["CONFLUENCE": true, "CONFLUENCE_FROM_JIRA": false]),
        ]
    ) { values in
        let jira = values["JIRA"] != nil
        let confluence = values["CONFLUENCE"] != nil
        // Confluence on Jira's account: only when Jira is on too, else Confluence's own fields.
        let fromJira = confluence && jira && values["CONFLUENCE_FROM_JIRA"] != nil
        var env = jira ? environment(values, ["JIRA_URL", "JIRA_USERNAME", "JIRA_API_TOKEN", "READ_ONLY_MODE"]) : [:]
        if confluence, !fromJira { env.merge(environment(values, ["CONFLUENCE_URL", "CONFLUENCE_USERNAME", "CONFLUENCE_API_TOKEN"])) { $1 } }
        env["CONFLUENCE_FROM_JIRA"] = fromJira ? "true" : "false"
        return .stdio(command: values["command"] ?? "atlassian-mcp", args: ["stdio"], env: env)
    }

    /// YouTrack, OpenProject or Redmine with AI Studio's own server: its address, a key, and writes when allowed.
    private static func tracker(_ id: String, _ name: String, summary: String, docs: String, key: String, keyLabel: String, keyHint: String, placeholder: String) -> MCPPreset {
        let prefix = id.uppercased()
        return MCPPreset(
            id: id, name: name, summary: summary, category: .work, needs: "", docs: URL(string: docs)!,
            fields: [
                .init("\(prefix)_URL", "Server", placeholder: placeholder, required: true),
                .init(key, keyLabel, kind: .secret, placeholder: keyHint, required: true),
                .init("\(prefix)_ALLOW_WRITES", "Allow comments, status changes and new items", kind: .toggle(value: "true")),
            ] + caFields(prefix)
        ) { values in
            .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", id],
                   env: environment(values, ["\(prefix)_URL", key, "\(prefix)_ALLOW_WRITES", "\(prefix)_CA_SHA256", "\(prefix)_CA_FILE", "\(prefix)_SKIP_VERIFY"]))
        }
    }

    static let youtrack = tracker(
        "youtrack", "YouTrack", summary: "Projects and issues found by YouTrack's query language, with fields and comments, with AI Studio’s own server — nothing to install. Comments, commands (State, Assignee…) and new issues only when allowed.",
        docs: "https://www.jetbrains.com/help/youtrack/server/manage-permanent-token.html", key: "YOUTRACK_TOKEN", keyLabel: "Permanent token",
        keyHint: "perm:… — Profile → Account Security → Tokens", placeholder: "https://acme.youtrack.cloud")
    static let openproject = tracker(
        "openproject", "OpenProject", summary: "Projects and work packages with filters, statuses and activities, with AI Studio’s own server — nothing to install. Comments, status changes and new work packages only when allowed.",
        docs: "https://www.openproject.org/docs/api/introduction/", key: "OPENPROJECT_API_KEY", keyLabel: "API key",
        keyHint: "My account → Access tokens → API", placeholder: "https://acme.openproject.com")
    static let redmine = tracker(
        "redmine", "Redmine", summary: "Projects and issues with filters, journals, statuses and trackers, with AI Studio’s own server — nothing to install. Notes, status changes and new issues only when allowed.",
        docs: "https://www.redmine.org/projects/redmine/wiki/Rest_api", key: "REDMINE_API_KEY", keyLabel: "API access key",
        keyHint: "My account → API access key", placeholder: "https://redmine.example.com")

    static let linear = MCPPreset(
        id: "linear", name: "Linear",
        summary: "Linear’s own hosted server: issues, projects, cycles, comments and documents. Signs in through the browser with OAuth the first time an agent uses it.",
        category: .work, needs: "", docs: URL(string: "https://linear.app/docs/mcp")!, fields: []
    ) { _ in
        .http(url: "https://mcp.linear.app/mcp", headers: [:])
    }

    /// AI Studio's own server; KUBE_ and READ_ONLY_MODE as k8s-mcp names them, so the Kubernetes page reads either
    /// the same way. Its tools only read: READ_ONLY_MODE is the page's, for its Scale, Restart and Delete.
    static let kubernetes = MCPPreset(
        id: "kubernetes", name: "Kubernetes",
        summary: "The clusters of your kubeconfig with AI Studio’s own server — nothing to install. Agents read the cluster’s health, what went wrong in a period with the crashed containers’ last lines, logs and events for a period, what is near its limits, and objects; Secrets only by their keys. Limit it to test contexts unless you mean production.",
        category: .infrastructure, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("KUBECONFIG", "Kubeconfig", placeholder: "~/.kube/config"),
            .init("KUBE_CONTEXTS_ALLOWED", "Contexts allowed", placeholder: "my-test-cluster, my-dev-cluster; any when empty"),
            .init("KUBE_CONTEXT", "Default context", placeholder: "The kubeconfig's current one when empty"),
            .init("KUBE_NAMESPACES_FILTER", "Namespaces", placeholder: "shine, shine-test; any when empty"),
            .init("READ_ONLY_MODE", "Allow scale, restart and pod delete on the Kubernetes page", kind: .toggle(value: "false")),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "kube"],
               env: environment(values, ["KUBECONFIG", "KUBE_CONTEXTS_ALLOWED", "KUBE_CONTEXT", "KUBE_NAMESPACES_FILTER", "READ_ONLY_MODE"]))
    }

    /// The external k8s-mcp, as servers added before AI Studio had its own were made.
    static let kubernetesK8sMCP = MCPPreset(
        id: "kubernetes-k8s-mcp", name: "Kubernetes (k8s-mcp)",
        summary: "The clusters of your kubeconfig with k8s-mcp: pods and why they fail, logs, events and objects of any kind, read-only; scaling, rollout restarts and pod deletes when allowed. Limit it to test contexts unless you mean production.",
        category: .infrastructure, needs: "k8s-mcp", docs: URL(string: "https://github.com/rtmo0/mcp-k8s")!,
        fields: [
            .init("command", "k8s-mcp binary", placeholder: "~/.cargo/bin/k8s-mcp", default: "k8s-mcp", required: true),
            .init("KUBECONFIG", "Kubeconfig", placeholder: "~/.kube/config"),
            .init("KUBE_CONTEXTS_ALLOWED", "Contexts allowed", placeholder: "my-test-cluster, my-dev-cluster; any when empty"),
            .init("KUBE_CONTEXT", "Default context", placeholder: "The kubeconfig's current one when empty"),
            .init("KUBE_NAMESPACES_FILTER", "Namespaces", placeholder: "shine, shine-test; any when empty"),
            .init("READ_ONLY_MODE", "Allow scale, rollout restart and pod delete", kind: .toggle(value: "false")),
        ]
    ) { values in
        .stdio(
            command: values["command"] ?? "k8s-mcp", args: ["stdio"],
            env: environment(values, ["KUBECONFIG", "KUBE_CONTEXTS_ALLOWED", "KUBE_CONTEXT", "KUBE_NAMESPACES_FILTER", "READ_ONLY_MODE"])
        )
    }

    static let vault = MCPPreset(
        id: "vault", name: "Vault",
        summary: "HashiCorp Vault with AI Studio’s own server — nothing to install. The Databases page shows the KV secrets to you, values behind an eye, with their versions; agents learn paths, field names, versions and metadata but never a value. Sign in through OIDC (Keycloak and the like) as vault login does, or with a token.",
        category: .infrastructure, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("VAULT_ADDR", "Address", placeholder: "https://vault.example.com", required: true),
            .init("VAULT_AUTH_METHOD", "Sign in with", placeholder: "oidc or token; oidc when a role is given", default: "oidc"),
            .init("VAULT_OIDC_ROLE", "OIDC role", placeholder: "default — the role must allow http://localhost:8250/oidc/callback"),
            .init("VAULT_AUTH_MOUNT", "OIDC mount", placeholder: "oidc"),
            .init("VAULT_TOKEN", "Token", kind: .secret, placeholder: "Only for token sign-in; otherwise AI Studio keeps the signed-in token in the Keychain"),
            .init("VAULT_NAMESPACE", "Namespace", placeholder: "Vault Enterprise or HCP only"),
            .init("VAULT_CACERT", "Certificate authority", placeholder: "~/vault/ca.pem — when the server's certificate is its own"),
            .init("VAULT_SKIP_VERIFY", "Don't check the server's certificate", kind: .toggle(value: "true")),
            .init("VAULT_ALLOW_WRITES", "Allow writes: new versions, deletes, generated secrets", kind: .toggle(value: "true")),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "vault"],
               env: environment(values, ["VAULT_ADDR", "VAULT_AUTH_METHOD", "VAULT_OIDC_ROLE", "VAULT_AUTH_MOUNT", "VAULT_TOKEN", "VAULT_NAMESPACE", "VAULT_CACERT",
                                         "VAULT_SKIP_VERIFY", "VAULT_ALLOW_WRITES"]))
    }

    /// A self-hosted server's certificate (`ServerTrust`): its own authority's SHA-256, as the server's error names
    /// it, or its certificate file — Elasticsearch under ECK signs with one this Mac doesn't know; or no check at all.
    static func caFields(_ prefix: String) -> [MCPPreset.Field] {
        [
            .init("\(prefix)_SKIP_VERIFY", "Don't check the server's certificate", kind: .toggle(value: "true"), section: "Server's certificate"),
            .init("\(prefix)_CA_SHA256", "Trusted CA (SHA-256)", placeholder: "When the server signs with its own authority; Check names it", section: "Server's certificate",
                  shownWhen: ["\(prefix)_SKIP_VERIFY": false]),
            .init("\(prefix)_CA_FILE", "Or its certificate file", placeholder: "/path/to/ca.pem", section: "Server's certificate",
                  shownWhen: ["\(prefix)_SKIP_VERIFY": false]),
        ]
    }

    static let prometheus = monitoring("Prometheus", "PromQL queries and active alerts", "https://prometheus.io/docs/prometheus/latest/querying/api/")
    static let grafana = monitoring("Grafana", "Search dashboards by name and tag", "https://grafana.com/docs/grafana/latest/developers/http_api/folder_dashboard_search/")
    static let sentry = monitoring("Sentry", "Search grouped issues in an organization", "https://docs.sentry.io/api/events/list-an-organizations-issues/")

    private static func monitoring(_ name: String, _ summary: String, _ docs: String) -> MCPPreset {
        let kind = name.lowercased()
        let prefix = name.uppercased()
        let fields: [MCPPreset.Field] = [
            .init(prefix + "_URL", "Address", placeholder: "https://host", required: true),
            .init(prefix + "_TOKEN", "Bearer token", kind: .secret, required: kind == "sentry")
        ] + (kind == "sentry" ? [.init("SENTRY_ORGANIZATION", "Organization slug", required: true)] : [])
        return MCPPreset(id: kind, name: name, summary: summary, category: .infrastructure, needs: "",
                         docs: URL(string: docs)!, fields: fields) { values in
            .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", kind], env: environment(values, fields.map(\.id)))
        }
    }

    static let apm = MCPPreset(
        id: "apm", name: "APM",
        summary: "Traces and errors with AI Studio’s own APM server — nothing to install. Elastic APM through Elasticsearch, or Jaeger, which OpenTelemetry sends to: services, their operations, slow and failed traces, one trace as a tree of spans, errors grouped. Read-only.",
        category: .infrastructure, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("APM_URL", "Address", placeholder: "Elasticsearch, https://host:9200; or Jaeger's query service, http://host:16686", required: true),
            .init("APM_BACKEND", "Backend", placeholder: "elastic or jaeger; found by itself when empty"),
            .init("APM_API_KEY", "Elasticsearch API key", kind: .secret, placeholder: "The encoded key"),
            .init("APM_USERNAME", "User", placeholder: "When it signs in with a user and password"),
            .init("APM_PASSWORD", "Password", kind: .secret),
            .init("APM_TOKEN", "Bearer token", kind: .secret, placeholder: "When a proxy in front of it wants one"),
            .init("APM_INDICES", "Indices", placeholder: "traces-apm*,logs-apm.error*,apm-* by default"),
        ] + caFields("APM")
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "apm"],
               env: environment(values, ["APM_URL", "APM_BACKEND", "APM_API_KEY", "APM_USERNAME", "APM_PASSWORD", "APM_TOKEN", "APM_INDICES", "APM_CA_SHA256", "APM_CA_FILE", "APM_SKIP_VERIFY"]))
    }

    static let kafka = MCPPreset(
        id: "kafka", name: "Kafka", summary: "Topics, messages, consumer groups and lag with AI Studio’s own Kafka server — nothing to install. Reading never commits offsets; producing only when allowed. The Databases page shows the cluster too.",
        category: .streaming, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("BOOTSTRAP_SERVERS", "Brokers", placeholder: "broker-1:9092,broker-2:9092", required: true),
            .init("KAFKA_API_KEY", "User or API key", kind: .secret, placeholder: "empty when the cluster doesn't sign in"),
            .init("KAFKA_API_SECRET", "Password or API secret", kind: .secret),
            .init("KAFKA_SECURITY_PROTOCOL", "Security", placeholder: "SASL_SSL with a key, PLAINTEXT without; or SSL, SASL_PLAINTEXT"),
            .init("KAFKA_SASL_MECHANISM", "SASL mechanism", placeholder: "PLAIN, SCRAM-SHA-256, SCRAM-SHA-512 or OAUTHBEARER"),
            .init("KAFKA_SASL_OAUTHBEARER_TOKEN_ENDPOINT_URL", "OAuth token URL", placeholder: "OAUTHBEARER: the key and secret above are the client's; without it the secret is the token"),
            .init("KAFKA_SASL_OAUTHBEARER_SCOPE", "OAuth scope"),
            .init("KAFKA_SASL_OAUTHBEARER_EXTENSIONS", "OAuth extensions", placeholder: "logicalCluster=lkc-…,identityPoolId=pool-… for Confluent Cloud"),
            .init("KAFKA_SSL_CA_LOCATION", "Certificate authority", placeholder: "~/kafka/ca.pem — when the cluster's certificate is its own"),
            .init("KAFKA_SSL_CERTIFICATE_LOCATION", "Client certificate", placeholder: "~/kafka/client.pem — for brokers that ask for one"),
            .init("KAFKA_SSL_KEY_LOCATION", "Client key", placeholder: "~/kafka/client.key — PEM"),
            .init("KAFKA_SSL_KEY_PASSWORD", "Client key password", kind: .secret, placeholder: "when the key is encrypted"),
            .init("KAFKA_SSL_KEYSTORE_LOCATION", "Keystore", placeholder: "~/kafka/client.p12 — PKCS#12, instead of the certificate and key"),
            .init("KAFKA_SSL_KEYSTORE_PASSWORD", "Keystore password", kind: .secret),
            .init("SCHEMA_REGISTRY_ENDPOINT", "Schema registry", placeholder: "https://psrc-….confluent.cloud or http://localhost:8081 — Avro, Protobuf and JSON messages read with their schemas"),
            .init("SCHEMA_REGISTRY_API_KEY", "Schema registry key", kind: .secret),
            .init("SCHEMA_REGISTRY_API_SECRET", "Schema registry secret", kind: .secret),
            .init("KAFKA_ALLOW_WRITES", "Allow producing", kind: .toggle(value: "true")),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "kafka"], env: environment(values, [
            "BOOTSTRAP_SERVERS", "KAFKA_API_KEY", "KAFKA_API_SECRET", "KAFKA_SECURITY_PROTOCOL", "KAFKA_SASL_MECHANISM", "KAFKA_SASL_OAUTHBEARER_TOKEN_ENDPOINT_URL",
            "KAFKA_SASL_OAUTHBEARER_SCOPE", "KAFKA_SASL_OAUTHBEARER_EXTENSIONS", "KAFKA_SSL_CA_LOCATION",
            "KAFKA_SSL_CERTIFICATE_LOCATION", "KAFKA_SSL_KEY_LOCATION", "KAFKA_SSL_KEY_PASSWORD", "KAFKA_SSL_KEYSTORE_LOCATION",
            "KAFKA_SSL_KEYSTORE_PASSWORD", "SCHEMA_REGISTRY_ENDPOINT", "SCHEMA_REGISTRY_API_KEY", "SCHEMA_REGISTRY_API_SECRET", "KAFKA_ALLOW_WRITES",
        ]))
    }

    static let rabbitmq = MCPPreset(
        id: "rabbitmq", name: "RabbitMQ", summary: "Queues, exchanges, bindings and messages with Amazon MQ’s server, for any RabbitMQ with the management plugin; read-only unless changes are allowed. The Databases page shows the queues too.",
        category: .streaming, needs: "uv", docs: URL(string: "https://github.com/amazon-mq/mcp-server-rabbitmq")!,
        fields: [
            .init("url", "Management URL", placeholder: "https://mq.example.com — http://localhost:15672 without TLS", required: true),
            .init("user", "User", placeholder: "guest", required: true),
            .init("password", "Password", kind: .secret),
            .init("allow", "Allow changes", kind: .toggle(value: "--allow-mutative-tools")),
        ]
    ) { values in
        var args = ["amq-mcp-server-rabbitmq@latest", "--v4"]
        if let allow = values["allow"] { args.append(allow) }
        return .stdio(command: "uvx", args: args, env: ["RABBITMQ_MANAGEMENT_ENDPOINT": rabbitEndpoint(values)])
    }

    /// The management URL with the user and password in it, escaped, as the server reads them.
    static func rabbitEndpoint(_ values: [String: String]) -> String {
        let url = values["url"] ?? ""
        guard var components = URLComponents(string: url), components.host != nil else { return url }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        components.percentEncodedUser = values["user"]?.addingPercentEncoding(withAllowedCharacters: unreserved)
        components.percentEncodedPassword = values["password"]?.addingPercentEncoding(withAllowedCharacters: unreserved)
        return components.string ?? url
    }

    static let mongodb = MCPPreset(
        id: "mongodb", name: "MongoDB",
        summary: "Collections, queries, schema, indexes and plans with AI Studio’s own MongoDB server — nothing to install. Filters and documents in mongosh syntax; inserts, updates and deletes only when it isn’t read-only. The Databases page shows the data too.",
        category: .databases, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("MDB_MCP_CONNECTION_STRING", "Connection string", kind: .secret, placeholder: "mongodb://user:password@host:27017/db", required: true),
            .init("MDB_MCP_READ_ONLY", "Read only", kind: .toggle(value: "true"), default: "true"),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "mongodb"], env: environment(values, ["MDB_MCP_CONNECTION_STRING", "MDB_MCP_READ_ONLY"]))
    }

    /// A SQL database served by AI Studio's own SQL server, with the settings MCP Toolbox used for it.
    private static func sql(_ id: String, _ name: String, prefix: String, port: String) -> MCPPreset {
        MCPPreset(
            id: id, name: name,
            summary: "Tables, columns, indexes, plans and SQL with AI Studio’s own server — nothing to install. Queries run read-only; statements that change data only when it isn’t read-only. The Databases page shows the tables too.",
            category: .databases, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
            fields: [
                .init("\(prefix)_HOST", "Host", placeholder: "localhost", default: "localhost", required: true),
                .init("\(prefix)_PORT", "Port", placeholder: port, default: port, required: true),
                .init("\(prefix)_DATABASE", "Database", required: true),
                .init("\(prefix)_USER", "User", required: true),
                .init("\(prefix)_PASSWORD", "Password", kind: .secret, required: true),
                .init("\(prefix)_READ_ONLY", "Read only", kind: .toggle(value: "true"), default: "true"),
            ]
        ) { values in
            .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"],
                   env: environment(values, ["HOST", "PORT", "DATABASE", "USER", "PASSWORD", "READ_ONLY"].map { "\(prefix)_\($0)" }))
        }
    }

    static let postgres = sql("postgres", "PostgreSQL", prefix: "POSTGRES", port: "5432")
    static let mysql = sql("mysql", "MySQL", prefix: "MYSQL", port: "3306")
    static let sqlServer = sql("mssql", "SQL Server", prefix: "MSSQL", port: "1433")

    static let clickhouse = MCPPreset(
        id: "clickhouse", name: "ClickHouse",
        summary: "Databases, tables, plans and SQL with AI Studio’s own server — nothing to install. Queries run with ClickHouse’s readonly setting; statements that change data only when writes are allowed. The Databases page shows the tables too.",
        category: .databases, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("CLICKHOUSE_HOST", "Host", placeholder: "localhost", required: true),
            .init("CLICKHOUSE_PORT", "HTTP port", placeholder: "8443 with TLS, 8123 without"),
            .init("CLICKHOUSE_USER", "User", default: "default", required: true),
            .init("CLICKHOUSE_PASSWORD", "Password", kind: .secret),
            .init("CLICKHOUSE_DATABASE", "Database"),
            .init("CLICKHOUSE_SECURE", "TLS", kind: .toggle(value: "true"), default: "true"),
            .init("CLICKHOUSE_ALLOW_WRITE_ACCESS", "Allow writes", kind: .toggle(value: "true")),
        ]
    ) { values in
        var env = environment(values, ["CLICKHOUSE_HOST", "CLICKHOUSE_PORT", "CLICKHOUSE_USER", "CLICKHOUSE_PASSWORD", "CLICKHOUSE_DATABASE", "CLICKHOUSE_ALLOW_WRITE_ACCESS"])
        env["CLICKHOUSE_SECURE"] = values["CLICKHOUSE_SECURE"] ?? "false"
        return .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "sql"], env: env)
    }

    static let redis = MCPPreset(
        id: "redis", name: "Redis",
        summary: "Keys, values of every type and redis-cli commands with AI Studio’s own server — nothing to install. Commands that change data only when it isn’t read-only. The Databases page shows the keys too.",
        category: .databases, needs: "", docs: URL(string: "https://github.com/ai-da-tech/ai-studio/blob/main/docs/ROADMAP.md")!,
        fields: [
            .init("REDIS_HOST", "Host", placeholder: "127.0.0.1", default: "127.0.0.1", required: true),
            .init("REDIS_PORT", "Port", placeholder: "6379", default: "6379"),
            .init("REDIS_DB", "Database", placeholder: "0"),
            .init("REDIS_USERNAME", "User", placeholder: "default"),
            .init("REDIS_PWD", "Password", kind: .secret),
            .init("REDIS_SSL", "TLS", kind: .toggle(value: "true")),
            .init("REDIS_SSL_CA_CERTS", "Certificate authority", placeholder: "~/redis/ca.crt — when the server's certificate is its own"),
            .init("REDIS_SSL_CERTFILE", "Client certificate", placeholder: "~/redis/client.crt — when the server wants one"),
            .init("REDIS_SSL_KEYFILE", "Client key", placeholder: "~/redis/client.key"),
            .init("REDIS_READ_ONLY", "Read only", kind: .toggle(value: "true"), default: "true"),
        ]
    ) { values in
        .stdio(command: MCPServerConfig.builtinCommand, args: ["mcp", "redis"],
               env: environment(values, ["REDIS_HOST", "REDIS_PORT", "REDIS_DB", "REDIS_USERNAME", "REDIS_PWD", "REDIS_SSL", "REDIS_SSL_CA_CERTS", "REDIS_SSL_CERTFILE",
                                         "REDIS_SSL_KEYFILE", "REDIS_READ_ONLY"]))
    }

    static let s3 = MCPPreset(
        id: "s3", name: "S3", summary: "Buckets and objects through AWS’s API server (aws s3 and s3api commands), with an access key or an AWS profile; an endpoint for S3-compatible storage. With a key, the Databases page shows the buckets too.",
        category: .storage, needs: "uv", docs: URL(string: "https://github.com/awslabs/mcp/tree/main/src/aws-api-mcp-server")!,
        fields: [
            .init("AWS_ACCESS_KEY_ID", "Access key ID", kind: .secret),
            .init("AWS_SECRET_ACCESS_KEY", "Secret access key", kind: .secret),
            .init("AWS_ENDPOINT_URL_S3", "Endpoint", placeholder: "https://storage.yandexcloud.net — empty for AWS"),
            .init("AWS_REGION", "Region", placeholder: "eu-central-1", default: "us-east-1"),
            .init("AWS_API_MCP_PROFILE_NAME", "AWS profile", placeholder: "instead of a key: a profile of ~/.aws"),
            .init("READ_OPERATIONS_ONLY", "Read only", kind: .toggle(value: "true"), default: "true"),
        ]
    ) { values in
        .stdio(command: "uvx", args: ["awslabs.aws-api-mcp-server@latest"],
               env: environment(values, ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_ENDPOINT_URL_S3", "AWS_REGION", "AWS_API_MCP_PROFILE_NAME", "READ_OPERATIONS_ONLY"]))
    }
}

extension MCPServerConfig {
    /// The command of servers built into AI Studio: its own executable, found when the server starts, since the
    /// app may move.
    public static let builtinCommand = "ai-studio"

    public var isBuiltin: Bool {
        if case .stdio(let command, _, _) = transport { command == Self.builtinCommand } else { false }
    }

    /// Whether it reads Kubernetes clusters: AI Studio's own server, k8s-mcp, or one set with KUBE_ variables. Its
    /// contexts and namespaces are its project's Kubernetes page's.
    public var readsKubernetes: Bool {
        guard case .stdio(let command, let args, let env) = transport else { return false }
        return (command == Self.builtinCommand && args == ["mcp", "kube"]) || command.hasSuffix("k8s-mcp") || env.keys.contains { $0.hasPrefix("KUBE_") }
    }

    /// A server once run with npx or uv that AI Studio now has built in — MongoDB's, ClickHouse's and Redis's
    /// official servers and MCP Toolbox's PostgreSQL, MySQL and SQL Server — as the built-in one, with the same
    /// settings; one reached through mcp-remote as the remote server itself; nil for any other.
    public var builtinReplacement: MCPServerConfig? {
        guard case .stdio(let command, let args, let env) = transport else { return nil }
        let program = (command as NSString).lastPathComponent
        var server = self
        if program == "uv" || program == "uvx" {
            if args.contains(where: { $0 == "mcp-clickhouse" || $0.hasPrefix("mcp-clickhouse@") || $0.hasPrefix("mcp-clickhouse==") }) {
                server.transport = .stdio(command: Self.builtinCommand, args: ["mcp", "sql"], env: env)
                return server
            }
            if args.contains(where: { $0 == "redis-mcp-server" || $0.hasPrefix("redis-mcp-server@") || $0.hasPrefix("redis-mcp-server==") }) {
                server.transport = .stdio(command: Self.builtinCommand, args: ["mcp", "redis"], env: env)
                return server
            }
            return nil
        }
        guard program == "npx" else { return nil }
        // mcp-remote only bridged a remote server to stdio and signed in to it; AI Studio does both itself.
        if let index = args.firstIndex(where: { $0 == "mcp-remote" || $0.hasPrefix("mcp-remote@") }),
           let url = args.dropFirst(index + 1).first(where: { $0.hasPrefix("https://") || $0.hasPrefix("http://") }) {
            server.transport = .http(url: url, headers: [:])
            return server
        }
        if args.contains(where: { $0 == "mongodb-mcp-server" || $0.hasPrefix("mongodb-mcp-server@") }) {
            server.transport = .stdio(command: Self.builtinCommand, args: ["mcp", "mongodb"], env: env)
            return server
        }
        if args.contains(where: { $0 == "@toolbox-sdk/server" || $0.hasPrefix("@toolbox-sdk/server@") }),
           let prebuilt = args.first(where: { $0.hasPrefix("--prebuilt=") })?.dropFirst("--prebuilt=".count), ["postgres", "mysql", "mssql"].contains(prebuilt) {
            server.transport = .stdio(command: Self.builtinCommand, args: ["mcp", "sql"], env: env)
            return server
        }
        return nil
    }

    /// The server with the built-in command replaced by AI Studio's executable; one AI Studio now has built in
    /// runs as that.
    public func resolvingBuiltin(executable: String) -> MCPServerConfig {
        let config = builtinReplacement ?? self
        guard case .stdio(let command, let args, let env) = config.transport, command == Self.builtinCommand else { return config }
        var server = config
        server.transport = .stdio(command: executable, args: args, env: env)
        return server
    }
}
