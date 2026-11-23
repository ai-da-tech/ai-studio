// swift-tools-version: 6.2
import PackageDescription

// AI Studio's core, kept apart from the app so it builds and tests without it.
// Modules are added as their roadmap stage starts (docs/ROADMAP.md): MCPKit, Sensors.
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
        // Where projects run: Docker Sandboxes now; SSH next (docs/ROADMAP.md, stage 3.5).
        .library(name: "Environments", targets: ["Environments"]),
        // Syntax highlighting of the project's files, with tree-sitter.
        .library(name: "CodeHighlighting", targets: ["CodeHighlighting"]),
        .executable(name: "studio-render-icons", targets: ["RenderIcons"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", from: "0.25.0"),
        // Grammars: the language list of docs/ROADMAP.md grows one package at a time.
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.4-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", from: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", from: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", from: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", from: "0.24.8"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown", from: "0.5.4")
    ],
    targets: [
        .target(name: "AgentKit"),
        .target(name: "Providers", dependencies: ["AgentKit"]),
        .target(name: "BuiltinTools", dependencies: ["AgentKit"]),
        .target(name: "StudioArt"),
        .target(name: "Store", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Environments", dependencies: ["Store", "BuiltinTools"]),
        .target(name: "CodeHighlighting", dependencies: [
            .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
            .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            .product(name: "TreeSitterGo", package: "tree-sitter-go"),
            .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
            .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
            .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
            .product(name: "TreeSitterMarkdown", package: "tree-sitter-markdown"),
        ], resources: [
            // JavaScript's highlight queries, which TypeScript's build on (see Resources/javascript/README.md).
            .copy("Resources/javascript")
        ]),
        .executableTarget(name: "RenderIcons", dependencies: ["StudioArt"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"]),
        .testTarget(name: "ProvidersTests", dependencies: ["Providers"]),
        .testTarget(name: "BuiltinToolsTests", dependencies: ["BuiltinTools"]),
        .testTarget(name: "StudioArtTests", dependencies: ["StudioArt"]),
        .testTarget(name: "CodeHighlightingTests", dependencies: ["CodeHighlighting"]),
        .testTarget(name: "EnvironmentsTests", dependencies: ["Environments", "Store"]),
        .testTarget(name: "StoreTests", dependencies: ["Store", .product(name: "GRDB", package: "GRDB.swift")])
    ]
)
