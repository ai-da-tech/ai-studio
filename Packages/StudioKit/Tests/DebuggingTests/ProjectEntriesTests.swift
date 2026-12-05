import Debugging
import Environments
import Foundation
import Running
import Testing

@Suite struct ProjectEntriesTests {
    static func write(_ files: [String: String], in root: URL) throws {
        for (path, text) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    @Test func aProjectWithoutLaunchJSONStillDebugsItsApps() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "entries-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write([
            "app/pubspec.yaml": "name: app\ndependencies:\n  flutter:\n    sdk: flutter\n",
            "app/lib/main.dart": "import 'package:flutter/material.dart';\n\nvoid main() {\n  runApp(const MyApp());\n}\n",
            "server/go.mod": "module example.com/server\n\ngo 1.25\n",
            "server/main.go": "package main\n\nfunc main() {\n}\n",
            "server/cmd/tool/main.go": "package main\n\nfunc main() {\n}\n",
            "server/cmd/README.md": "not a command\n",
            "engine/Cargo.toml": "[package]\nname = \"engine\"\nversion = \"0.1.0\"\n",
            "engine/src/main.rs": "fn main() {\n    println!(\"hi\");\n}\n",
            "engine/src/bin/extra.rs": "fn main() {}\n",
            "engine/src/lib.rs": "pub fn f() {}\n",
        ], in: root)
        let folder = root.path(percentEncoded: false)
        let runs = await RunDiscovery.discover(on: LocalHost(), folders: [folder])
        let configurations = await ProjectEntries.configurations(for: runs, on: LocalHost())
        let names = configurations.map(\.name).sorted()
        #expect(names == ["Cargo: engine/src/bin/extra.rs", "Cargo: engine/src/main.rs", "Flutter: app/lib/main.dart",
                          "Go: server/cmd/tool/main.go", "Go: server/main.go"])
        let flutter = try #require(configurations.first { $0.name.hasPrefix("Flutter") })
        #expect(flutter.type == "dart")
        #expect(flutter.arguments["name"]?.stringValue == "Flutter: app/lib/main.dart")
        let go = try #require(configurations.first { $0.name == "Go: server/cmd/tool/main.go" })
        #expect(go.type == "go")
        #expect(go.arguments["program"]?.stringValue?.hasSuffix("server/cmd/tool") == true)
    }
}
