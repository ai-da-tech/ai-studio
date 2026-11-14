// swift-tools-version: 6.2
import PackageDescription

// Nimb's core, kept apart from the app so it builds and tests without it.
// Modules are added as their roadmap stage starts (docs/ROADMAP.md): Providers, MCPKit, Sensors, Store.
let package = Package(
    name: "NimbKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "AgentKit", targets: ["AgentKit"]),
        // Drawing only: app icons and other artwork shared by the app and the icon renderer.
        .library(name: "NimbArt", targets: ["NimbArt"]),
        .executable(name: "nimb-render-icons", targets: ["RenderIcons"])
    ],
    targets: [
        .target(name: "AgentKit"),
        .target(name: "NimbArt"),
        .executableTarget(name: "RenderIcons", dependencies: ["NimbArt"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"])
    ]
)
