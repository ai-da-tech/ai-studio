// swift-tools-version: 6.2
import PackageDescription

// AI Studio's core, kept apart from the app so it builds and tests without it.
// Modules are added as their roadmap stage starts (docs/ROADMAP.md): MCPKit, Sensors, Store.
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
        .executable(name: "studio-render-icons", targets: ["RenderIcons"])
    ],
    targets: [
        .target(name: "AgentKit"),
        .target(name: "Providers", dependencies: ["AgentKit"]),
        .target(name: "BuiltinTools", dependencies: ["AgentKit"]),
        .target(name: "StudioArt"),
        .executableTarget(name: "RenderIcons", dependencies: ["StudioArt"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"]),
        .testTarget(name: "ProvidersTests", dependencies: ["Providers"]),
        .testTarget(name: "BuiltinToolsTests", dependencies: ["BuiltinTools"]),
        .testTarget(name: "StudioArtTests", dependencies: ["StudioArt"])
    ]
)
