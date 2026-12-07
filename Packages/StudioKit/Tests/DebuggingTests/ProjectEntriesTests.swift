@testable import Debugging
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

    @Test func pythonWebAppsDebugUnderTheirServers() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "entries-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write([
            "service/requirements.txt": "fastapi==0.115.6\nuvicorn[standard]==0.34.0\n",
            "service/app/__init__.py": "",
            "service/app/main.py": "from fastapi import FastAPI\n\ndef create_app() -> FastAPI:\n    app = FastAPI()\n    return app\n\n\napp = create_app()\n",
            "site/requirements.txt": "flask\n",
            "site/app.py": "from flask import Flask\n\nweb = Flask(__name__)\n",
            "admin/pyproject.toml": "[project]\nname = \"admin\"\n",
            "admin/manage.py": "import os\nos.environ.setdefault('DJANGO_SETTINGS_MODULE', 'admin.settings')\nfrom django.core.management import execute_from_command_line\n",
        ], in: root)
        let folder = root.path(percentEncoded: false)
        let runs = await RunDiscovery.discover(on: LocalHost(), folders: [folder])
        let configurations = await ProjectEntries.configurations(for: runs, on: LocalHost())
        #expect(configurations.map(\.name).sorted() == ["Python: admin/manage.py (Django)", "Python: service/app/main.py (FastAPI)", "Python: site/app.py (Flask)"])
        let fastAPI = try #require(configurations.first { $0.name.hasSuffix("(FastAPI)") })
        #expect(fastAPI.arguments["module"]?.stringValue == "uvicorn")
        #expect(fastAPI.arguments["args"]?.arrayValue?.first?.stringValue == "app.main:app")
        #expect(fastAPI.workspace.hasSuffix("service"))
        #expect(fastAPI.prepare?.contains("requirements.txt") == true)
        let flask = try #require(configurations.first { $0.name.hasSuffix("(Flask)") })
        #expect(flask.arguments["args"]?.arrayValue?.map { $0.stringValue ?? "" } == ["--app", "app:web", "run", "--no-debugger", "--no-reload"])
        let django = try #require(configurations.first { $0.name.hasSuffix("(Django)") })
        #expect(django.arguments["args"]?.arrayValue?.map { $0.stringValue ?? "" } == ["runserver", "--noreload"])
    }

    @Test func packageScriptsDebugUnderNode() {
        let runs = [
            RunConfiguration(name: "npm run test", source: .npm, place: "sdk", steps: [.init(command: "npm run test", folder: "/p/sdk")]),
            RunConfiguration(name: "pnpm run dev", source: .npm, steps: [.init(command: "pnpm run dev", folder: "/p")]),
            RunConfiguration(name: "npm run build", source: .npm, steps: [.init(command: "npm run build", folder: "/p")]),
        ]
        let configurations = ProjectEntries.packageScripts(in: runs)
        #expect(configurations.map(\.name) == ["npm: sdk/test", "pnpm: dev"])
        #expect(configurations[0].type == "pwa-node")
        #expect(configurations[0].arguments["runtimeArgs"]?.arrayValue?.map { $0.stringValue ?? "" } == ["run", "test"])
        #expect(configurations[1].arguments["runtimeExecutable"]?.stringValue == "pnpm")
    }

    @Test func aWebFrontEndIsDebuggedInChromeAtItsDevServer() throws {
        let vite = Data(#"{"scripts": {"dev": "vite", "build": "vite build"}, "dependencies": {"vue": "^3"}, "devDependencies": {"vite": "^7"}}"#.utf8)
        let configuration = try #require(ProjectEntries.browserApp(packageJSON: vite, folder: "/w/web", place: "web", manager: "pnpm"))
        #expect(configuration.name == "Chrome: web/dev (Vite)")
        #expect(configuration.type == "pwa-chrome")
        #expect(configuration.arguments["url"]?.stringValue == "${prepared:url}")
        #expect(configuration.arguments["webRoot"]?.stringValue == "/w/web")
        #expect(configuration.background?.hasPrefix("BROWSER=none pnpm run dev") == true)
        let angular = Data(#"{"scripts": {"start": "ng serve"}, "devDependencies": {"@angular/cli": "^20"}}"#.utf8)
        #expect(ProjectEntries.browserApp(packageJSON: angular, folder: "/w", place: "", manager: "npm")?.name == "Chrome: start (Angular)")
        let server = Data(#"{"scripts": {"dev": "tsx watch src/index.ts"}, "dependencies": {"express": "^5"}}"#.utf8)
        #expect(ProjectEntries.browserApp(packageJSON: server, folder: "/w", place: "", manager: "npm") == nil)
    }

    /// The dev server's script finds the address in Vite's coloured output and says it's ready.
    @Test func theDevServersAddressIsFound() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ais-dev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = #"printf '  VITE v7 ready\n  Local:   \033[36mhttp://localhost:\033[1m5173\033[22m/\033[39m\n  Network: http://0.0.0.0:5173/\n'"#
        let package = try JSONSerialization.data(withJSONObject: ["scripts": ["dev": script]])
        try package.write(to: folder.appendingPathComponent("package.json"))
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; " + ProjectEntries.devServer(manager: "npm", script: "dev")]
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(output.contains("@ai-studio:url=http://localhost:5173/\n@ai-studio:ready"), "\(output)")
    }
}
