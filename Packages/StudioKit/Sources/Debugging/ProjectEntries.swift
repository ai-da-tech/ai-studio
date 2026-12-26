import AgentKit
import Environments
import Foundation
import Running

/// Debug configurations a project has without a launch.json, as VS Code's language extensions offer them: the app of
/// each Flutter, Dart, Go, Rust, Python, .NET and Swift project the run configurations found, from the file that
/// holds its `main` — `lib/main.dart`, `bin/*.dart`, `main.go` and `cmd/*/main.go`, `src/main.rs` and `src/bin/*.rs`,
/// `main.py`, `Program.cs`, `Sources/*/main.swift`.
public enum ProjectEntries {
    /// The kinds of project whose entry points are looked for.
    static let sources: Set<RunConfiguration.Source> = [.flutter, .dart, .go, .cargo, .python, .dotnet, .swift]

    /// Each project's folders once, with the kind it is.
    static func projects(in runs: [RunConfiguration]) -> [(source: RunConfiguration.Source, folder: String, place: String)] {
        var seen = Set<String>()
        return runs.compactMap { run in
            guard sources.contains(run.source), let folder = run.steps.last?.folder, seen.insert("\(run.source.rawValue)|\(folder)").inserted else { return nil }
            return (run.source, folder, run.place)
        }
    }

    /// The files that may hold a project's `main`, relative to its folder; `list` gives a subfolder's entries as a
    /// host lists them, folders ending in `/`.
    static func candidates(_ source: RunConfiguration.Source, list listing: (String) async -> [String]) async -> [String] {
        func files(_ folder: String) async -> [String] { await listing(folder).filter { !$0.hasSuffix("/") } }
        func folders(_ folder: String) async -> [String] { await listing(folder).filter { $0.hasSuffix("/") }.map { String($0.dropLast()) } }
        switch source {
        case .flutter:
            return ["lib/main.dart"]
        case .dart:
            return await files("bin").filter { $0.hasSuffix(".dart") }.sorted().map { "bin/\($0)" }
        case .go:
            return ["main.go"] + (await folders("cmd")).sorted().map { "cmd/\($0)/main.go" }
        case .cargo:
            return ["src/main.rs"] + (await files("src/bin")).filter { $0.hasSuffix(".rs") }.sorted().map { "src/bin/\($0)" }
        case .python:
            return ["main.py", "app.py", "__main__.py"]
        case .dotnet:
            return ["Program.cs"]
        case .swift:
            return (await folders("Sources")).sorted().map { "Sources/\($0)/main.swift" }
        default:
            return []
        }
    }

    /// The configurations for the projects among `runs`, named by language and file (`Flutter: app/lib/main.dart`).
    /// A Flutter app's device is chosen when it starts.
    public static func configurations(for runs: [RunConfiguration], on host: any ProjectHost) async -> [DebugConfiguration] {
        var configurations: [DebugConfiguration] = []
        let projects = projects(in: runs)
        var directories: [String] = []
        if host is SandboxHost {
            for project in projects {
                _ = await candidates(project.source) { subfolder in
                    directories.append((project.folder as NSString).appendingPathComponent(subfolder))
                    return []
                }
            }
        }
        let listing = await DiscoveryBatch(on: host, directories: directories)
        var candidatesByProject: [[String]] = []
        var paths: [String] = []
        for project in projects {
            let files = await candidates(project.source) { subfolder in
                await listing.list((project.folder as NSString).appendingPathComponent(subfolder))
            }
            candidatesByProject.append(files)
            let inputs = files + (project.source == .python ? pythonWebFiles : [])
            paths += inputs.map { (project.folder as NSString).appendingPathComponent($0) }
        }
        let batch = await DiscoveryBatch(on: host, files: paths)
        for (project, files) in zip(projects, candidatesByProject) {
            for relative in files {
                let path = (project.folder as NSString).appendingPathComponent(relative)
                guard let data = await batch.read(path) else { continue }
                let fileName = (relative as NSString).lastPathComponent
                guard let entry = EntryPoints.find(fileName: fileName, text: String(decoding: data, as: UTF8.self)).first(where: { $0.kind == .main }),
                      let configuration = DebugConfiguration.entry(entry, folder: (path as NSString).deletingLastPathComponent, file: fileName) else { continue }
                let shown = project.place.isEmpty ? relative : (project.place as NSString).appendingPathComponent(relative)
                configurations.append(configuration.named("\(project.source.title): \(shown)"))
            }
            guard project.source == .python else { continue }
            for relative in pythonWebFiles {
                let path = (project.folder as NSString).appendingPathComponent(relative)
                guard let data = await batch.read(path),
                      let web = pythonWebApp(relative, text: String(decoding: data, as: UTF8.self), folder: project.folder) else { continue }
                let shown = project.place.isEmpty ? relative : (project.place as NSString).appendingPathComponent(relative)
                let name = "Python: \(shown) (\(web.framework))"
                var fields = web.fields
                fields["name"] = .string(name)
                configurations.append(DebugConfiguration(name: name, type: "python", request: "launch", arguments: .object(fields),
                                                         workspace: project.folder, prepare: pythonEnvironment))
            }
        }
        configurations += packageScripts(in: runs)
        if host is LocalHost { configurations += await browserApps(in: runs, on: host) }
        return configurations
    }

    /// A web front end — React, Vue, Angular, Svelte… under Vite, Next.js, Nuxt, Create React App, the Angular or
    /// Vue CLI — debugged in Chrome as VS Code's JavaScript debugger does: its dev server is started and kept for
    /// the session, and Chrome opens at the address the server prints, with breakpoints in the project's sources.
    static func browserApps(in runs: [RunConfiguration], on host: any ProjectHost) async -> [DebugConfiguration] {
        var found: [DebugConfiguration] = []
        var seen = Set<String>()
        for run in runs where run.source == .npm {
            guard let step = run.steps.last, seen.insert(step.folder).inserted,
                  let data = try? await host.read((step.folder as NSString).appendingPathComponent("package.json")) else { continue }
            let manager = step.command.split(separator: " ").first.map(String.init) ?? "npm"
            if let configuration = browserApp(packageJSON: data, folder: step.folder, place: run.place, manager: manager) { found.append(configuration) }
        }
        return found
    }

    /// The configuration for one package, nil when it isn't a web front end with a dev script.
    static func browserApp(packageJSON data: Data, folder: String, place: String, manager: String) -> DebugConfiguration? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = object["scripts"] as? [String: Any] else { return nil }
        let dependencies = ((object["dependencies"] as? [String: Any]) ?? [:]).merging((object["devDependencies"] as? [String: Any]) ?? [:]) { $1 }
        let frameworks: [(package: String, title: String)] = [
            ("next", "Next.js"), ("nuxt", "Nuxt"), ("@angular/cli", "Angular"), ("@vue/cli-service", "Vue CLI"),
            ("react-scripts", "Create React App"), ("@sveltejs/kit", "SvelteKit"), ("vite", "Vite"),
        ]
        guard let framework = frameworks.first(where: { dependencies[$0.package] != nil }),
              let script = ["dev", "start", "serve"].first(where: { scripts[$0] != nil }) else { return nil }
        let name = "Chrome: " + (place.isEmpty ? script : "\(place)/\(script)") + " (\(framework.title))"
        return DebugConfiguration(
            name: name, type: "pwa-chrome", request: "launch",
            arguments: .object(["name": .string(name), "type": .string("pwa-chrome"), "request": .string("launch"),
                                "url": .string("${prepared:url}"), "webRoot": .string(folder), "cwd": .string(folder)]),
            workspace: folder, background: devServer(manager: manager, script: script)
        )
    }

    /// Runs the dev script and, at the first local address it prints (colours taken out, 0.0.0.0 as localhost),
    /// says it's ready with that address.
    static func devServer(manager: String, script: String) -> String {
        [
            "BROWSER=none \(manager) run \(script) 2>&1 | while IFS= read -r line; do",
            "printf '%s\\n' \"$line\";",
            "if [ -z \"$url\" ]; then",
            "url=$(printf '%s' \"$line\" | tr -d '\\033' | sed -E 's/\\[[0-9;]*m//g' | grep -oE 'https?://(localhost|127\\.0\\.0\\.1|0\\.0\\.0\\.0|\\[::1\\]):[0-9]+(/[A-Za-z0-9._~/%-]*)?' | head -1 | sed 's#0\\.0\\.0\\.0#localhost#');",
            "if [ -n \"$url\" ]; then echo \"@ai-studio:url=$url\"; echo '@ai-studio:ready'; fi;",
            "fi; done",
        ].joined(separator: " ")
    }

    /// The package scripts worth debugging — `start`, `dev`, `serve`, `test` — under VS Code's JavaScript debugger,
    /// which follows the Node processes the script starts, as VS Code's npm scripts view debugs them.
    static func packageScripts(in runs: [RunConfiguration]) -> [DebugConfiguration] {
        runs.compactMap { run -> DebugConfiguration? in
            guard run.source == .npm, let step = run.steps.last else { return nil }
            let words = step.command.split(separator: " ").map(String.init)
            guard words.count == 3, ["npm", "pnpm", "yarn", "bun"].contains(words[0]), words[1] == "run",
                  ["start", "dev", "serve", "test"].contains(words[2]) else { return nil }
            let name = "\(words[0]): " + (run.place.isEmpty ? words[2] : "\(run.place)/\(words[2])")
            return DebugConfiguration(
                name: name, type: "pwa-node", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("pwa-node"), "request": .string("launch"),
                                    "runtimeExecutable": .string(words[0]), "runtimeArgs": .array([.string("run"), .string(words[2])]),
                                    "cwd": .string(step.folder), "console": .string("internalConsole"),
                                    "skipFiles": .array([.string("<node_internals>/**")])]),
                workspace: step.folder
            )
        }
    }

    /// Where a Python web app is usually made, relative to its project's folder.
    static let pythonWebFiles = ["main.py", "app.py", "app/main.py", "src/main.py", "asgi.py", "wsgi.py", "manage.py"]

    /// A Python web app as VS Code's Python extension debugs one: FastAPI or Starlette under uvicorn, Flask under
    /// its own server, Django's `manage.py runserver` — reloaders off, so breakpoints are in the process debugged.
    static func pythonWebApp(_ relative: String, text: String, folder: String) -> (framework: String, fields: [String: JSONValue])? {
        let common: [String: JSONValue] = ["type": .string("python"), "request": .string("launch"), "cwd": .string(folder),
                                           "console": .string("internalConsole"), "justMyCode": .bool(true)]
        if (relative as NSString).lastPathComponent == "manage.py" {
            guard text.contains("django") else { return nil }
            return ("Django", common.merging(["program": .string((folder as NSString).appendingPathComponent(relative)),
                                              "args": .array([.string("runserver"), .string("--noreload")]), "django": .bool(true)]) { $1 })
        }
        let module = String(relative.dropLast(3)).replacingOccurrences(of: "/", with: ".")
        // A top-level `app = FastAPI(…)`, or `app = create_app()` in a file that makes one.
        let assignments = text.split(separator: "\n").compactMap { line -> (name: String, call: String)? in
            guard let match = line.wholeMatch(of: /([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*[A-Za-z_.]+\s*)?=\s*([A-Za-z_][A-Za-z0-9_.]*)\(.*/) else { return nil }
            return (String(match.1), String(match.2))
        }
        let asgi = ["FastAPI", "fastapi.FastAPI", "Starlette", "Litestar"]
        if asgi.contains(where: { text.contains("\($0)(") }),
           let app = assignments.first(where: { asgi.contains($0.call) || ["create_app", "get_app", "make_app", "build_app"].contains($0.call) }) {
            let framework = text.contains("FastAPI(") ? "FastAPI" : text.contains("Litestar(") ? "Litestar" : "Starlette"
            return (framework, common.merging(["module": .string("uvicorn"), "args": .array([.string("\(module):\(app.name)")]), "jinja": .bool(true)]) { $1 })
        }
        if text.contains("Flask("), let app = assignments.first(where: { $0.call == "Flask" || $0.call == "flask.Flask" || $0.call == "create_app" }) {
            return ("Flask", common.merging(["module": .string("flask"),
                                             "args": .array([.string("--app"), .string("\(module):\(app.name)"), .string("run"), .string("--no-debugger"), .string("--no-reload")]),
                                             "jinja": .bool(true)]) { $1 })
        }
        return nil
    }

    /// Before a Python web app's first debug: without a virtual environment above it, one is made in `.venv` from
    /// `requirements.txt`, as VS Code offers to — with the Python the project names (`.python-version`, or its
    /// Dockerfile's `FROM python:3.12`), through uv when that Python isn't installed, else the newest there is.
    static let pythonEnvironment = [
        "( d=$(pwd); found=; while [ \"$d\" != / ]; do for v in .venv venv; do if [ -x \"$d/$v/bin/python\" ]; then found=1; fi; done; [ -n \"$found\" ] && break; d=$(dirname \"$d\"); done",
        "if [ -z \"$found\" ] && [ -f requirements.txt ]; then want=$(head -1 .python-version 2>/dev/null | grep -oE '^[0-9]+[.][0-9]+'); [ -n \"$want\" ] || want=$(grep -ohE '^(FROM|ARG) .*python:[0-9]+[.][0-9]+' Dockerfile 2>/dev/null | head -1 | grep -oE 'python:[0-9]+[.][0-9]+' | cut -d: -f2)",
        "py=; if [ -n \"$want\" ] && command -v python$want >/dev/null 2>&1; then py=python$want; fi",
        "if [ -z \"$py\" ] && [ -n \"$want\" ] && command -v uv >/dev/null 2>&1; then echo \"Making .venv with Python $want (uv) from requirements.txt…\"; { uv venv --quiet --python \"$want\" .venv && uv pip install --quiet --python .venv/bin/python -r requirements.txt; } || { rm -rf .venv; exit 1; }; exit 0; fi",
        "if [ -z \"$py\" ]; then py=python3; for p in python3.14 python3.13 python3.12 python3.11 python3.10; do if command -v $p >/dev/null 2>&1; then py=$p; break; fi; done; fi",
        "echo \"Making .venv with $py from requirements.txt…\"; { \"$py\" -m venv .venv && .venv/bin/python -m pip install --quiet --disable-pip-version-check -r requirements.txt; } || { rm -rf .venv; exit 1; }; fi )",
    ].joined(separator: "; ")
}

extension DebugConfiguration {
    /// The same configuration under another name, the adapter's arguments included.
    func named(_ name: String) -> DebugConfiguration {
        var arguments = arguments
        if case .object(var fields) = arguments {
            fields["name"] = .string(name)
            arguments = .object(fields)
        }
        return DebugConfiguration(name: name, type: type, request: request, arguments: arguments, preLaunchTask: preLaunchTask,
                                  workspace: workspace, prepare: prepare, background: background)
    }
}
