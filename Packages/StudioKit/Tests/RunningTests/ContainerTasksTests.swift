import Foundation
@testable import Running
import Testing

@Suite struct ContainerTasksTests {
    /// Crypto.API's case: built from the repository's root for amd64, through Rosetta on Apple silicon.
    var crypto: ContainerRun {
        var run = ContainerRun(label: "crypto-api")
        run.dockerfile = "${workspaceFolder}/src/Domains/SerialDomain/Services/Crypto.API/Dockerfile"
        run.context = "${workspaceFolder}"
        run.image = "crypto-api"
        run.platform = "linux/amd64"
        run.containerName = "crypto-api"
        run.ports = [.init(host: 8080, container: 8080), .init(host: 8081, container: 8081)]
        run.environment = ["GOMEMLIMIT": "512MiB"]
        run.dockerHost = "unix://${env:HOME}/.ai-studio/lima/docker/sock/docker.sock"
        return run
    }

    @Test func aRunIsKeptAsVSCodesBuildAndRunTasksAndReadBack() throws {
        let text = try crypto.saved(into: nil)
        let tasks = ContainerRun.taskList(text)
        #expect(tasks.map { $0["type"] as? String } == ["docker-build", "docker-run"])
        #expect(tasks[1]["dependsOn"] as? [String] == ["crypto-api: build"])
        #expect((tasks[0]["dockerBuild"] as? [String: Any])?["customOptions"] as? String == "--platform linux/amd64", "a CPU isn't VS Code's platform")
        let ports = (tasks[1]["dockerRun"] as? [String: Any])?["ports"] as? [[String: Any]]
        #expect(ports?.first?["containerPort"] as? Int == 8080)
        #expect(ContainerRun.all(in: text) == [crypto])
    }

    @Test func savingKeepsOtherTasksAndReplacesItsOwnInPlace() throws {
        let before = """
        {
          // a comment VS Code allows
          "version": "2.0.0",
          "tasks": [
            { "label": "lint", "type": "shell", "command": "make lint" },
            { "label": "old: build", "type": "docker-build", "dockerBuild": { "context": ".", "tag": "old" } },
            { "label": "old", "type": "docker-run", "dependsOn": ["old: build"], "dockerRun": { "image": "old" } },
            { "label": "test", "type": "shell", "command": "make test" },
          ]
        }
        """
        let after = try crypto.saved(into: before, replacing: "old")
        #expect(ContainerRun.taskList(after).compactMap { $0["label"] as? String } == ["lint", "crypto-api: build", "crypto-api", "test"])
        let gone = try ContainerRun.removed("crypto-api", from: after)
        #expect(ContainerRun.taskList(gone).compactMap { $0["label"] as? String } == ["lint", "test"])
    }

    @Test func theTasksRunAsDockerCommandLines() throws {
        let configurations = VSCodeTasks.parse(try crypto.saved(into: nil), workspace: "/src/shine")
        let run = try #require(configurations.first { $0.name == "crypto-api" })
        #expect(run.steps.count == 2, "the build first")
        #expect(run.steps[0].command == "docker build -f /src/shine/src/Domains/SerialDomain/Services/Crypto.API/Dockerfile -t crypto-api --platform linux/amd64 /src/shine")
        #expect(run.steps[1].command == "{ docker rm -f crypto-api >/dev/null 2>&1 || true; } && docker run --init --rm --name crypto-api -p 8080:8080 -p 8081:8081 -e GOMEMLIMIT=512MiB --platform linux/amd64 crypto-api")
        #expect(run.script.contains(#"export DOCKER_HOST="unix://${HOME}/.ai-studio/lima/docker/sock/docker.sock""#), "the shell fills in HOME")
    }

    @Test func vsCodesOwnFormsAreReadToo() {
        let text = """
        { "version": "2.0.0", "tasks": [
          { "label": "web", "type": "docker-run", "dockerRun": {
              "image": "nginx:1.29", "env": [{ "name": "A", "value": "1" }], "remove": false,
              "ports": [{ "containerPort": 80, "hostPort": 8088 }, { "containerPort": 53, "protocol": "udp" }],
              "volumes": [{ "localPath": "${workspaceFolder}/site", "containerPath": "/usr/share/nginx/html", "permissions": "ro" }],
              "extraHosts": [{ "hostname": "db", "ip": "10.0.0.5" }],
              "customOptions": "--platform=linux/arm64 --cpus 2" } }
        ] }
        """
        let run = ContainerRun.all(in: text)[0]
        #expect(!run.builds && run.image == "nginx:1.29" && run.environment == ["A": "1"])
        #expect(run.ports == [.init(host: 8088, container: 80), .init(host: nil, container: 53, udp: true)])
        #expect(run.platform == "linux/arm64" && run.runOptions == "--cpus 2")
        let command = VSCodeTasks.parse(text, workspace: "/w")[0].command
        #expect(command == "docker run --init -p 8088:80 -p 53/udp -e A=1 -v /w/site:/usr/share/nginx/html:ro --add-host db:10.0.0.5 --platform=linux/arm64 --cpus 2 nginx:1.29")
    }

    @Test func aDockerfileOffersTheLastStagesPorts() {
        let dockerfile = "FROM golang AS builder\nEXPOSE 9999\nFROM runtime\nEXPOSE 8040 8041/udp\nCMD [\"./app\"]\n"
        #expect(ContainerRun.exposedPorts(inDockerfile: dockerfile) == [.init(host: 8040, container: 8040), .init(host: 8041, container: 8041, udp: true)])
    }
}

@Suite struct ComposeAndDependenciesTests {
    let compose = """
    # the shop
    services:
      mongo:
        image: mongo:8
        ports:
          - "27017:27017"
      api:
        build: .
        ports:
          - 127.0.0.1:8080:8080
          - "9229"
          - target: 8081
            published: 8081
          - 5353:53/udp
        depends_on: [mongo]
    volumes:
      data:
    """

    @Test func aComposeFileOffersItsStackAndEachService() {
        #expect(ComposeFile.services(in: compose) == [.init(name: "mongo", ports: [27017]), .init(name: "api", ports: [8080, 8081])])
        let offered = RunDiscovery.configurations(file: "compose.yaml", place: "deploy", folder: "/w/deploy", workspace: "/w", text: compose, siblings: [])
        #expect(offered.map(\.name) == ["up · compose.yaml", "up mongo · compose.yaml", "up api · compose.yaml", "down · compose.yaml"])
        #expect(offered[0].command == ComposeFile.check + "docker compose -f 'compose.yaml' up --build" && offered[0].readyPorts == [27017, 8080, 8081])
        #expect(offered[2].readyPorts == [8080, 8081])
    }

    @Test func aContainerStartsWhatItDependsOnInTheBackgroundFirst() throws {
        var mongo = ContainerRun(label: "mongo")
        mongo.builds = false
        mongo.image = "mongo:8"
        mongo.containerName = "mongo"
        mongo.ports = [.init(host: 27017, container: 27017)]
        var api = ContainerRun(label: "api")
        api.image = "api"
        api.ports = [.init(host: 8080, container: 8080)]
        api.dependsOn = ["mongo", "compose: cache"]
        var text = try mongo.saved(into: nil)
        text = try api.saved(into: text, composeServices: [(label: "compose: cache", file: "${workspaceFolder}/compose.yaml", service: "cache")])
        #expect(ContainerRun.all(in: text).first { $0.label == "api" }?.dependsOn == ["mongo", "compose: cache"])

        let run = try #require(VSCodeTasks.parse(text, workspace: "/w").first { $0.name == "api" })
        #expect(run.steps.count == 4, "build, mongo, the compose service, then the container")
        #expect(run.steps[1].command.hasPrefix("{ docker rm -f mongo >/dev/null 2>&1 || true; } && docker run --init -d --rm --name mongo -p 27017:27017 mongo:8 >/dev/null && { command -v nc"))
        #expect(run.steps[1].command.contains("for port in 27017;"))
        #expect(run.steps[2].command == ComposeFile.check + "docker compose -f /w/compose.yaml up --build -d --wait cache")
        #expect(run.steps[3].command.contains("docker run --init --rm -p 8080:8080") && !run.steps[3].command.contains(" -d "), "the container itself in the foreground")
        #expect(run.readyPorts == [8080])
        // Run on its own, mongo is in the foreground.
        #expect(VSCodeTasks.parse(text, workspace: "/w").first { $0.name == "mongo" }?.command.contains(" -d ") == false)
    }

    @Test func aPortCountsAsServedOnlyWhileTheConnectionStaysOpen() async throws {
        // Nothing listens: not served.
        #expect(await PortProbe.serves(1) == false)
    }
}

@Suite struct ContainerDebugTests {
    let cryptoDockerfile = """
    FROM harbor.example/base-go-lang-1-26-cpro:latest AS builder
    WORKDIR /app

    COPY ./src/Domains/SerialDomain/Services/Crypto.API ./src/Crypto.API
    COPY ./src/Domains/SerialDomain/Services/Serial.Common ./src/Serial.Common

    WORKDIR /app/src/Crypto.API
    RUN go build -o crypto-api ./cmd/server/.

    FROM harbor.example/base-runtime-for-go-lang-1-26-cpro:latest
    WORKDIR /app
    COPY --from=builder /app/src/Crypto.API/crypto-api .
    EXPOSE 8040 8041
    CMD ["./crypto-api"]
    """

    @Test func theDockerfileSaysWhatToDebugAndWhereItsSourcesAre() {
        let guess = ContainerRun.debugGuess(dockerfile: cryptoDockerfile, context: "${workspaceFolder}")
        #expect(guess.program == "./crypto-api")
        #expect(guess.sources == [
            .init(local: "${workspaceFolder}/src/Domains/SerialDomain/Services/Crypto.API", remote: "/app/src/Crypto.API"),
            .init(local: "${workspaceFolder}/src/Domains/SerialDomain/Services/Serial.Common", remote: "/app/src/Serial.Common"),
        ])
        let simple = ContainerRun.debugGuess(dockerfile: "FROM golang\nWORKDIR /src\nCOPY . .\nRUN go build -o /app .\nENTRYPOINT /app\n", context: "${workspaceFolder}/svc")
        #expect(simple.program == "/app" && simple.sources == [.init(local: "${workspaceFolder}/svc", remote: "/src")])
    }

    @Test func debuggingRunsTheContainerUnderDelveAndAttachesToIt() throws {
        var run = ContainerRun(label: "api")
        run.image = "api"
        run.ports = [.init(host: 8080, container: 8080)]
        run.debug = .init(program: "./api", sources: [.init(local: "${workspaceFolder}", remote: "/src")])
        let tasks = try run.saved(into: nil)
        let launch = try LaunchFile.saved(run.debugConfiguration(), replacing: [], into: nil)
        #expect(ContainerRun.all(in: tasks, launch: launch) == [run], "read back, its debug container not a run of its own")

        let configurations = VSCodeTasks.parse(tasks, workspace: "/w")
        let debug = try #require(configurations.first { $0.name == "api: debug" })
        #expect(debug.steps.count == 4, "build, Delve, the container, the wait")
        #expect(debug.steps[1].command.hasPrefix(#"test -x "$HOME/.ai-studio/delve/linux-arm64/dlv" || docker run --rm -e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=arm64"#))
        let container = debug.steps[2].command
        #expect(container.contains("docker run --rm --name api-debug -p 8080:8080 -p 2345:2345"))
        #expect(container.contains(" -d --cap-add") && container.hasSuffix("./api >/dev/null"), "detached, the wait after it")
        #expect(container.contains(#"-v "${HOME}/.ai-studio/delve/linux-arm64/dlv:/dlv:ro""#), "the shell fills in HOME")
        #expect(container.contains("--cap-add SYS_PTRACE --security-opt seccomp=unconfined --entrypoint /dlv api exec --headless --listen=:2345 --api-version=2 --accept-multiclient --continue ./api"))
        #expect(!container.contains("--init"))
        #expect(debug.steps[3].command.contains("docker logs api-debug 2>&1 | grep -q 'API server listening at'"))

        let attach = try #require(LaunchFile.configurations(launch).first)
        #expect(attach["type"] as? String == "go" && attach["request"] as? String == "attach" && attach["mode"] as? String == "remote")
        #expect(attach["port"] as? Int == 2345 && attach["preLaunchTask"] as? String == "api: debug")

        // Without debugging, its tasks go.
        run.debug = nil
        let plain = try run.saved(into: tasks)
        #expect(ContainerRun.taskList(plain).compactMap { $0["label"] as? String } == ["api: build", "api"])
    }

    @Test func amd64IsDebuggedOnTheX86EngineWhereDelveStops() throws {
        let own = "unix://${env:HOME}/.ai-studio/lima/docker/sock/docker.sock"
        let intel = "unix://${env:HOME}/.ai-studio/lima/docker-amd64/sock/docker.sock"
        var run = ContainerRun(label: "api")
        run.image = "api"
        run.platform = "linux/amd64"
        run.dockerHost = own
        run.debug = .init(program: "./api", sources: [], dockerHost: intel)
        let tasks = try run.saved(into: nil)
        let launch = try LaunchFile.saved(run.debugConfiguration(), replacing: [], into: nil)
        #expect(ContainerRun.all(in: tasks, launch: launch) == [run], "the debug engine read back")

        let configurations = VSCodeTasks.parse(tasks, workspace: "/w")
        let ownHost = own.replacingOccurrences(of: "${env:HOME}", with: "${HOME}")
        let intelHost = intel.replacingOccurrences(of: "${env:HOME}", with: "${HOME}")
        let run1 = try #require(configurations.first { $0.name == "api" })
        #expect(run1.steps.allSatisfy { $0.environment["DOCKER_HOST"] == ownHost }, "the run stays on its engine")
        let debug = try #require(configurations.first { $0.name == "api: debug" })
        #expect(debug.steps.count == 4, "the image built on the x86 engine, Delve, the container, the wait")
        #expect(debug.steps[0].command.contains("docker build") && debug.steps[0].environment["DOCKER_HOST"] == intelHost,
                "each engine keeps its own images")
        #expect(debug.steps[1].command.contains("GOARCH=amd64") && debug.steps[1].environment["DOCKER_HOST"] == ownHost,
                "Delve cross-compiled on the fast engine")
        #expect(debug.steps[2].command.contains("delve/linux-amd64/dlv:/dlv:ro") && debug.steps[2].environment["DOCKER_HOST"] == intelHost)
        #expect(debug.steps[3].environment["DOCKER_HOST"] == intelHost)

        run.debug = nil
        #expect(ContainerRun.taskList(try run.saved(into: tasks)).compactMap { $0["label"] as? String } == ["api: build", "api"])
    }

    @Test func debuggerBuildsAreListedAndRemovedForTheNextRunToGetAgain() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "debuggers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let delve = root.appending(path: "delve"), debuggers = root.appending(path: "debuggers")
        #expect(ContainerRun.debuggerBuilds(.go, delve: delve, debuggers: debuggers).isEmpty)
        try FileManager.default.createDirectory(at: delve.appending(path: "linux-amd64"), withIntermediateDirectories: true)
        try Data("dlv".utf8).write(to: delve.appending(path: "linux-amd64/dlv"))
        try FileManager.default.createDirectory(at: debuggers.appending(path: "debugpy/debugpy"), withIntermediateDirectories: true)
        try Data("".utf8).write(to: debuggers.appending(path: "debugpy/debugpy/__main__.py"))
        #expect(ContainerRun.debuggerBuilds(.go, delve: delve, debuggers: debuggers).map(\.name) == ["linux-amd64"])
        #expect(ContainerRun.debuggerBuilds(.python, delve: delve, debuggers: debuggers).map(\.name) == ["debugpy"])
        try ContainerRun.removeDebuggerBuilds(.go, delve: delve, debuggers: debuggers)
        #expect(ContainerRun.debuggerBuilds(.go, delve: delve, debuggers: debuggers).isEmpty)
        #expect(ContainerRun.debuggerBuilds(.python, delve: delve, debuggers: debuggers).count == 1, "the other language's stays")
    }

    @Test func pythonIsDebuggedWithDebugpyMountedIn() throws {
        var run = ContainerRun(label: "api")
        run.image = "api"
        run.builds = false
        run.debug = .init(language: .python, program: "-m uvicorn app:app --host 0.0.0.0", sources: [.init(local: "${workspaceFolder}", remote: "/app")])
        let tasks = try run.saved(into: nil)
        let launch = try LaunchFile.saved(run.debugConfiguration(), replacing: [], into: nil)
        #expect(ContainerRun.all(in: tasks, launch: launch) == [run])
        let debug = try #require(VSCodeTasks.parse(tasks, workspace: "/w").first { $0.name == "api: debug" })
        #expect(debug.steps.count == 3, "debugpy, the container, the wait")
        #expect(debug.steps[0].command.contains("pip download -q --no-deps --only-binary=:all: --platform any"))
        let container = debug.steps[1].command
        #expect(container.contains(#"-v "${HOME}/.ai-studio/debuggers/debugpy:/opt/ai-studio/debugpy:ro""#))
        #expect(container.contains("--entrypoint python3 api /opt/ai-studio/debugpy/debugpy --listen 0.0.0.0:5678 --wait-for-client -m uvicorn app:app --host 0.0.0.0"))
        #expect(!container.contains("SYS_PTRACE"))
        #expect(debug.steps[2].command.contains("grep -qE ':162E [0-9A-F]+:0000 0A'"), "5678 among the listening sockets")
        let attach = try #require(LaunchFile.configurations(launch).first)
        #expect(attach["type"] as? String == "debugpy" && (attach["connect"] as? [String: Any])?["port"] as? Int == 5678)
        #expect((attach["pathMappings"] as? [[String: Any]])?.first?["remoteRoot"] as? String == "/app")
    }

    @Test func nodeStopsBeforeItsFirstLineUntilTheDebuggerAttaches() throws {
        var run = ContainerRun(label: "web")
        run.image = "web"
        run.builds = false
        run.debug = .init(language: .node, program: "server.js --verbose", sources: [.init(local: "${workspaceFolder}", remote: "/usr/src/app")])
        let tasks = try run.saved(into: nil)
        let launch = try LaunchFile.saved(run.debugConfiguration(), replacing: [], into: nil)
        #expect(ContainerRun.all(in: tasks, launch: launch) == [run])
        let debug = try #require(VSCodeTasks.parse(tasks, workspace: "/w").first { $0.name == "web: debug" })
        #expect(debug.steps.count == 2, "nothing to get: the inspector comes with Node")
        #expect(debug.steps[0].command.contains("--entrypoint node web --inspect-brk=0.0.0.0:9229 server.js --verbose"))
        #expect(debug.steps[1].command.contains("grep -q 'Debugger listening on'"))
        let attach = try #require(LaunchFile.configurations(launch).first)
        #expect(attach["type"] as? String == "node" && attach["continueOnAttach"] as? Bool == true && attach["remoteRoot"] as? String == "/usr/src/app")
    }

    @Test func dotnetRunsUnderNetcoredbgWhichTheDebuggerTellsToStartIt() throws {
        var run = ContainerRun(label: "svc")
        run.image = "svc"
        run.platform = "linux/amd64"
        run.builds = false
        run.debug = .init(language: .dotnet, program: "/app/Svc.dll", sources: [.init(local: "${workspaceFolder}", remote: "/src")])
        let tasks = try run.saved(into: nil)
        let launch = try LaunchFile.saved(run.debugConfiguration(), replacing: [], into: nil)
        #expect(ContainerRun.all(in: tasks, launch: launch) == [run])
        let debug = try #require(VSCodeTasks.parse(tasks, workspace: "/w").first { $0.name == "svc: debug" })
        let fetch = debug.steps[0].command
        #expect(fetch.contains("releases/download/\(NetCoreDbgRelease.containerVersion)/netcoredbg-linux-amd64.tar.gz"))
        #expect(fetch.contains(NetCoreDbgRelease.linux("amd64")!.sha256) && debug.steps[0].environment["DOCKER_HOST"] == nil)
        #expect(debug.steps[1].command.contains("--entrypoint /opt/ai-studio/netcoredbg/netcoredbg svc --interpreter=vscode --server=4711"))
        #expect(debug.steps[1].command.contains("--cap-add SYS_PTRACE"))
        let attach = try #require(LaunchFile.configurations(launch).first)
        #expect(attach["type"] as? String == "coreclr" && attach["request"] as? String == "launch" && attach["debugServer"] as? Int == 4711)
        #expect(attach["program"] as? String == "/app/Svc.dll" && attach["cwd"] as? String == "/app")
        #expect((attach["sourceFileMap"] as? [String: String])?["/src"] == "${workspaceFolder}")
    }

    @Test func theDockerfileTellsTheLanguage() {
        let python = ContainerRun.debugGuess(dockerfile: """
        FROM python:3.13-slim
        WORKDIR /app
        COPY . .
        CMD ["uvicorn", "app:app", "--host", "0.0.0.0"]
        """, context: "${workspaceFolder}")
        #expect(python.language == .python && python.program == "-m uvicorn app:app --host 0.0.0.0" && python.port == 5678)
        #expect(python.sources == [.init(local: "${workspaceFolder}", remote: "/app")])
        let node = ContainerRun.debugGuess(dockerfile: "FROM node:22-alpine\nWORKDIR /usr/src/app\nCOPY . .\nCMD node server.js", context: ".")
        #expect(node.language == .node && node.program == "server.js")
        let dotnet = ContainerRun.debugGuess(dockerfile: """
        FROM mcr.microsoft.com/dotnet/sdk:9.0 AS build
        WORKDIR /src
        COPY . .
        RUN dotnet publish -c Debug -o /out
        FROM mcr.microsoft.com/dotnet/aspnet:9.0
        WORKDIR /app
        COPY --from=build /out .
        ENTRYPOINT ["dotnet", "Svc.dll"]
        """, context: "${workspaceFolder}")
        #expect(dotnet.language == .dotnet && dotnet.program == "/app/Svc.dll" && dotnet.port == 4711)
        #expect(dotnet.sources == [.init(local: "${workspaceFolder}", remote: "/src")], "where it was built, as its PDBs say")
    }
}
