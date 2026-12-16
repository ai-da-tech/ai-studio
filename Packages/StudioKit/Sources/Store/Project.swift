import Foundation
import GRDB

/// What AI Studio works on: one or more repositories, the environment where their files live and commands run,
/// which agents work on it and which MCP servers they may use. Tasks hang off a project (docs/ROADMAP.md).
public struct Project: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    /// The repositories the project spans, the first one being its main one.
    public var repositories: [ProjectRepository]
    public var environment: ProjectEnvironment
    /// Handles of the agents working on the project, without `@`.
    public var agentIDs: [String]
    /// The MCP servers its agents may use.
    public var mcpServers: [MCPServerConfig]
    /// Trackers whose items become the project's tasks.
    public var taskSources: [TaskSourceConfig]
    /// The project's own agents, with one coordinator; empty keeps the built-in agents in `agentIDs`.
    public var team: [ProjectAgent]
    /// Commands run around its agents' tool calls.
    public var hooks: [ToolHook]
    /// What the built-in agents run on in this project, by handle, where it isn't what they run on everywhere; a
    /// team's agents keep theirs in `team`.
    public var engines: [String: AgentEngine]
    /// How its work is done: the branch a task goes on, commit messages, notes for every agent.
    public var rules: ProjectRules
    /// The skills of its roles — a team's agents and the built-in ones — by handle, where they aren't every shared one.
    public var roleSkills: [String: RoleSkills]
    /// The packs it links, by folder name in `~/.ai-studio/packs`: their rules and skills come under its own.
    public var packs: [String]
    /// Whether each task works in its own git worktree, on its own branch, so tasks run side by side without
    /// touching each other's files or the main working copy.
    public var worktrees: Bool
    /// The teams of people it follows in its tracker, for its Team page.
    public var peopleTeams: [PeopleTeam]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        repositories: [ProjectRepository],
        environment: ProjectEnvironment,
        agentIDs: [String] = ["default"],
        mcpServers: [MCPServerConfig] = [],
        taskSources: [TaskSourceConfig] = [],
        team: [ProjectAgent] = [],
        hooks: [ToolHook] = [],
        engines: [String: AgentEngine] = [:],
        rules: ProjectRules = ProjectRules(),
        roleSkills: [String: RoleSkills] = [:],
        packs: [String] = [],
        worktrees: Bool = false,
        peopleTeams: [PeopleTeam] = [],
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.repositories = repositories
        self.environment = environment
        self.agentIDs = agentIDs
        self.mcpServers = mcpServers
        self.taskSources = taskSources
        self.team = team
        self.hooks = hooks
        self.engines = engines
        self.rules = rules
        self.roleSkills = roleSkills
        self.packs = packs
        self.worktrees = worktrees
        self.peopleTeams = peopleTeams
        self.createdAt = createdAt
    }

    /// The folders of a project on this Mac, one per repository; empty for SSH and sandbox projects,
    /// whose files are elsewhere.
    public var localFolders: [URL] {
        guard environment == .local else { return [] }
        return repositories.compactMap { $0.path.isEmpty ? nil : URL(filePath: $0.path, directoryHint: .isDirectory) }
    }
}

/// One repository of a project: where its code comes from, and where its working copy is in the project's
/// environment — a folder on this Mac, on the SSH host, or the folder a sandbox is made from.
public struct ProjectRepository: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var source: ProjectSource
    /// The working copy's path in the environment; empty until it is checked out there.
    public var path: String

    public init(id: UUID = UUID(), name: String, source: ProjectSource, path: String) {
        self.id = id
        self.name = name
        self.source = source
        self.path = path
    }
}

/// Where a repository's code comes from.
public enum ProjectSource: Hashable, Sendable, Codable {
    /// A folder on this Mac.
    case folder(path: String)
    /// A git repository, cloned into the project's environment.
    case repository(url: String)
}

/// Where a project's files live and its commands run; one per project, shared by its repositories.
/// SSH commands run through it from stage 3.5.
public enum ProjectEnvironment: Hashable, Sendable, Codable {
    /// This Mac.
    case local
    /// A remote machine: a host name or address (or a Host from `~/.ssh/config`), and how to log in when it isn't
    /// all in the config.
    case ssh(host: String, login: SSHLogin? = nil)
    /// A Docker Sandbox (`sbx`): a microVM with private clones of the repositories, built from an sbx kit
    /// (`shell` when empty).
    case sandbox(kit: String)

    public enum Kind: String, CaseIterable, Sendable {
        case local, ssh, sandbox
    }

    public var kind: Kind {
        switch self {
        case .local: .local
        case .ssh: .ssh
        case .sandbox: .sandbox
        }
    }

    /// The project's own copy in a sandbox, where agents may act freely.
    public var isIsolated: Bool {
        if case .sandbox = self { true } else { false }
    }

    // Written as Swift wrote it before, `{"sandbox":{"kit":""}}`; an Apple container, which AI Studio no longer offers
    // (the user, 2026-12-16: it is containerisation, not a sandbox), is read as a Docker Sandbox, still apart from the Mac.
    private enum CodingKeys: String, CodingKey { case local, ssh, sandbox, container }
    private enum SSHKeys: String, CodingKey { case host, login }
    private enum SandboxKeys: String, CodingKey { case kit }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.ssh) {
            let ssh = try values.nestedContainer(keyedBy: SSHKeys.self, forKey: .ssh)
            self = .ssh(host: try ssh.decode(String.self, forKey: .host), login: try ssh.decodeIfPresent(SSHLogin.self, forKey: .login))
        } else if values.contains(.sandbox) {
            let sandbox = try values.nestedContainer(keyedBy: SandboxKeys.self, forKey: .sandbox)
            self = .sandbox(kit: try sandbox.decodeIfPresent(String.self, forKey: .kit) ?? "")
        } else if values.contains(.container) {
            self = .sandbox(kit: "")
        } else {
            self = .local
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local:
            _ = values.nestedContainer(keyedBy: SandboxKeys.self, forKey: .local)
        case .ssh(let host, let login):
            var ssh = values.nestedContainer(keyedBy: SSHKeys.self, forKey: .ssh)
            try ssh.encode(host, forKey: .host)
            try ssh.encodeIfPresent(login, forKey: .login)
        case .sandbox(let kit):
            var sandbox = values.nestedContainer(keyedBy: SandboxKeys.self, forKey: .sandbox)
            try sandbox.encode(kit, forKey: .kit)
        }
    }
}

/// How to log in to an SSH host, as an SSH client asks for it. A password isn't kept here but in the keychain,
/// under `passwordAccount`.
public struct SSHLogin: Hashable, Sendable, Codable {
    public enum Method: String, Hashable, Sendable, Codable, CaseIterable {
        /// Keys from the SSH agent and `~/.ssh/config`, as `ssh` finds them itself.
        case agent
        /// A private key file.
        case key
        case password
    }

    public var user: String?
    public var port: Int?
    public var method: Method
    public var keyFile: String?

    public init(user: String? = nil, port: Int? = nil, method: Method = .agent, keyFile: String? = nil) {
        self.user = user
        self.port = port
        self.method = method
        self.keyFile = keyFile
    }

    /// The keychain account of the password for `host` with this user and port.
    public func passwordAccount(host: String) -> String {
        "ssh-password:\(user.map { "\($0)@" } ?? "")\(host):\(port ?? 22)"
    }
}

extension Project: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "project"

    /// Repositories, environment and lists are stored as JSON, so new kinds need no migration.
    public static func databaseJSONEncoder(for column: String) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}
