// swift-tools-version: 6.2
import PackageDescription

// AI Studio's core, kept apart from the app so it builds and tests without it.
// Modules are added as their roadmap stage starts (docs/ROADMAP.md).
let package = Package(
    name: "StudioKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "AgentKit", targets: ["AgentKit"]),
        // Model backends: the Claude API and OpenAI-compatible servers.
        .library(name: "Providers", targets: ["Providers"]),
        // The agent's own tools: files, Spotlight, shell, clipboard, screenshot, open.
        .library(name: "BuiltinTools", targets: ["BuiltinTools"]),
        // Drawing only: app icons and other artwork shared by the app and the icon renderer.
        .library(name: "StudioArt", targets: ["StudioArt"]),
        // What AI Studio keeps between launches, in SQLite: projects, later sessions, the feed and memory.
        .library(name: "Store", targets: ["Store"]),
        // The login keychain, for API keys and MCP servers' tokens and passwords.
        .library(name: "Secrets", targets: ["Secrets"]),
        // Where projects run: this Mac, SSH hosts and Docker Sandboxes.
        .library(name: "Environments", targets: ["Environments"]),
        // The project's repositories as the Git page and the Changes panel show them: read on its host, newest read shown.
        .library(name: "SourceControl", targets: ["SourceControl"]),
        // MCP servers: connecting a project's servers and giving their tools to agents.
        .library(name: "MCPKit", targets: ["MCPKit"]),
        .library(name: "Databases", targets: ["Databases"]),
        // Kubernetes clusters, read straight from their API servers: kubeconfig contexts, objects, logs.
        .library(name: "Kube", targets: ["Kube"]),
        // S3 and storage speaking it: buckets and objects over HTTPS, signed with Signature Version 4.
        .library(name: "S3", targets: ["S3"]),
        // RabbitMQ through its management HTTP API: queues, exchanges, bindings and messages.
        .library(name: "RabbitMQ", targets: ["RabbitMQ"]),
        // Kafka through its own protocol: metadata, offsets, messages, consumer groups.
        .library(name: "Kafka", targets: ["Kafka"]),
        .library(name: "Vault", targets: ["Vault"]),
        // AI Studio's own MCP servers, run as `AIStudio mcp <name>`: Kafka for now.
        .library(name: "StudioServers", targets: ["StudioServers"]),
        // @lead: the tools it runs a goal's tasks with.
        .library(name: "Orchestration", targets: ["Orchestration"]),
        // The code editor for the project's files: CodeEdit's source editor, in AI Studio's colours.
        .library(name: "CodeEditing", targets: ["CodeEditing"]),
        // Running a project's tasks on its host: VS Code tasks, Makefile targets, package scripts, language commands.
        .library(name: "Running", targets: ["Running"]),
        // Debugging over the Debug Adapter Protocol: launch.json, adapters on the project's host, sessions.
        .library(name: "Debugging", targets: ["Debugging"]),
        // A browser agents drive — open, read, click, type, look — on this Mac or through a project's host.
        .library(name: "Browsing", targets: ["Browsing"]),
        // External coding agents over the Agent Client Protocol: the registry's catalog, installing, sessions.
        .library(name: "AgentClients", targets: ["AgentClients"]),
        // Task sources: trackers whose items become a project's tasks — GitHub issues first.
        .library(name: "TaskSources", targets: ["TaskSources"]),
        // Updating AI Studio from its GitHub releases: checked, verified and swapped in.
        .library(name: "Updates", targets: ["Updates"]),
        // Dictation: what is said into this Mac's microphone, transcribed on the Mac.
        .library(name: "Dictation", targets: ["Dictation"]),
        // Calls: both sides of a call transcribed on this Mac, hints from an agent, the summary and the tasks after.
        .library(name: "Calls", targets: ["Calls"]),
        // Language servers (LSP): completion, hover, definitions and diagnostics, on the project's host.
        .library(name: "LanguageServers", targets: ["LanguageServers"]),
        // Terminals inside AI Studio: a shell on this Mac, an SSH host or in a sandbox, in SwiftTerm's view.
        .library(name: "Terminals", targets: ["Terminals"]),
        // Models on this Mac: llama.cpp, downloaded from its releases and checked, serving one model on the loopback.
        .library(name: "LocalInference", targets: ["LocalInference"]),
        // A Docker Engine on this Mac without Docker Desktop: Lima's machine, and Docker's API over its socket.
        .library(name: "Containers", targets: ["Containers"]),
        // Agents answering in messengers: Telegram's Bot API by long polling.
        .library(name: "Messengers", targets: ["Messengers"]),
        .executable(name: "studio-render-icons", targets: ["RenderIcons"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "0.12.1"),
        // A source editor on tree-sitter, with its languages: highlighting, folding, minimap, find and replace.
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor", from: "0.15.2"),
        // A terminal emulator (xterm, VT100) with an AppKit view over a pseudo-terminal.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.99.5")
    ],
    targets: [
        .target(name: "AgentKit"),
        .target(name: "Secrets"),
        .target(name: "Providers", dependencies: ["AgentKit", "Secrets"]),
        .target(name: "BuiltinTools", dependencies: ["AgentKit"]),
        .target(name: "StudioArt"),
        .target(name: "Store", dependencies: ["Secrets", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Environments", dependencies: ["AgentKit", "Store", "BuiltinTools", "Secrets"],
                resources: [.copy("gitlab_release.py")]),
        .target(name: "Orchestration", dependencies: ["AgentKit", "Store"]),
        .target(name: "MCPKit", dependencies: ["AgentKit", "Store", "Secrets", .product(name: "MCP", package: "swift-sdk")]),
        .target(name: "Databases", dependencies: ["MCPKit", "Secrets", "Updates"]),
        .target(name: "Kube", dependencies: ["MCPKit", "Databases", "Secrets", "Updates"]),
        .target(name: "S3"),
        .target(name: "RabbitMQ"),
        .target(name: "Kafka", dependencies: ["Secrets"]),
        .target(name: "Vault", dependencies: ["Secrets"]),
        .target(name: "StudioServers", dependencies: ["AgentKit", "Kafka", "Databases", "Kube", "Vault", "Secrets", .product(name: "MCP", package: "swift-sdk")]),
        // tree-sitter-vue's parser, for highlighting Vue single-file components (CodeEdit's languages have no Vue).
        .target(name: "TreeSitterVue", exclude: ["LICENSE"], cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CodeEditing", dependencies: ["Updates", "TreeSitterVue", .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor")]),
        .target(name: "Running", dependencies: ["AgentKit", "Environments", "BuiltinTools"]),
        .target(name: "SourceControl", dependencies: ["Environments", "CodeEditing"]),
        .target(name: "Debugging", dependencies: ["AgentKit", "Environments", "Running", "LanguageServers"]),
        .target(name: "Browsing", dependencies: ["AgentKit", "Environments"]),
        .target(name: "AgentClients", dependencies: ["AgentKit", "Environments", "BuiltinTools", "Store"]),
        .target(name: "TaskSources", dependencies: ["Store", "Secrets", "AgentKit", "MCPKit"]),
        .target(name: "Updates"),
        .target(name: "Dictation"),
        .target(name: "Calls", dependencies: ["Dictation"]),
        .target(name: "LanguageServers", dependencies: ["AgentKit", "Environments"]),
        .target(name: "Terminals", dependencies: ["Environments", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .target(name: "LocalInference", dependencies: ["BuiltinTools", "AgentKit", "Providers", "Updates", "Store"]),
        .target(name: "Messengers", dependencies: ["AgentKit"]),
        .target(name: "Containers", dependencies: ["Updates", "AgentKit"]),
        .executableTarget(name: "RenderIcons"),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"]),
        .testTarget(name: "SourceControlTests", dependencies: ["SourceControl", "Environments"]),
        .testTarget(name: "ProvidersTests", dependencies: ["Providers"]),
        .testTarget(name: "BuiltinToolsTests", dependencies: ["BuiltinTools"]),
        .testTarget(name: "StudioArtTests", dependencies: ["StudioArt"]),
        .testTarget(name: "CodeEditingTests", dependencies: ["CodeEditing", "Updates", .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor")]),
        .testTarget(name: "DatabasesTests", dependencies: ["Databases"]),
        .testTarget(name: "KubeTests", dependencies: ["Kube", "Databases", "Updates"]),
        .testTarget(name: "S3Tests", dependencies: ["S3"]),
        .testTarget(name: "RabbitMQTests", dependencies: ["RabbitMQ"]),
        .testTarget(name: "KafkaTests", dependencies: ["Kafka", "Secrets"]),
        .testTarget(name: "SecretsTests", dependencies: ["Secrets"]),
        .testTarget(name: "TerminalsTests", dependencies: ["Terminals", "Environments"]),
        .testTarget(name: "VaultTests", dependencies: ["Vault", "Secrets"]),
        .testTarget(name: "StudioServersTests", dependencies: ["StudioServers", "Kafka", "Databases", "Kube", "Vault", "Secrets", .product(name: "MCP", package: "swift-sdk")]),
        .testTarget(name: "MCPKitTests", dependencies: ["MCPKit", "AgentKit", "Store", "Secrets", .product(name: "MCP", package: "swift-sdk")]),
        .testTarget(name: "OrchestrationTests", dependencies: ["Orchestration", "AgentKit", "Store", "Providers"]),
        .testTarget(name: "EvalsTests", dependencies: ["AgentKit", "Providers", "Environments", "Orchestration"]),
        .testTarget(name: "EnvironmentsTests", dependencies: ["Environments", "Store", "AgentKit", "Secrets", "Providers"]),
        .testTarget(name: "AgentClientsTests", dependencies: ["AgentClients", "Environments", "AgentKit", "BuiltinTools", "Orchestration", "Store"], exclude: ["fake_acp_agent.py", "fake_codex_app_server.py"]),
        .testTarget(name: "BrowsingTests", dependencies: ["Browsing", "Environments", "AgentKit"]),
        .testTarget(name: "DebuggingTests", dependencies: ["Debugging", "Environments", "AgentKit", "Running", "Store"], exclude: ["fake_js_debug.py"]),
        .testTarget(name: "TaskSourcesTests", dependencies: ["TaskSources", "Store", "Secrets", "AgentKit", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "RunningTests", dependencies: ["Running", "Environments", "AgentKit"]),
        .testTarget(name: "UpdatesTests", dependencies: ["Updates"]),
        .testTarget(name: "DictationTests", dependencies: ["Dictation"]),
        .testTarget(name: "CallsTests", dependencies: ["Calls", "Dictation"]),
        .testTarget(name: "LanguageServersTests", dependencies: ["LanguageServers", "Environments", "AgentKit"]),
        .testTarget(name: "LocalInferenceTests", dependencies: ["LocalInference", "AgentKit", "Updates"]),
        .testTarget(name: "ContainersTests", dependencies: ["Containers", "Updates", "AgentKit"]),
        .testTarget(name: "MessengersTests", dependencies: ["Messengers", "AgentKit"]),
        .testTarget(name: "StoreTests", dependencies: ["Store", .product(name: "GRDB", package: "GRDB.swift")])
    ]
)
