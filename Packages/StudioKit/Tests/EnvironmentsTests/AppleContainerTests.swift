@testable import Environments
import BuiltinTools
import Foundation
import Store
import Testing

@Suite struct AppleContainerTests {
    private func kits(_ names: String...) -> [SandboxKits.Kit] {
        SandboxKits.all.filter { names.contains($0.name) }
    }

    @Test func theImageWithoutKitsIsDebianWithAnAgent() {
        let file = ContainerImage.dockerfile(kits: [])
        #expect(file.hasPrefix("# syntax=docker/dockerfile:1\n"))
        #expect(file.contains("FROM debian:trixie-slim AS ai-studio-base"))
        #expect(file.contains("useradd -m -s /bin/bash -u 1000 agent"))
        #expect(file.contains("FROM ai-studio-base AS ai-studio\n"))
        #expect(file.hasSuffix("USER agent\nWORKDIR /home/agent\nCMD [\"sleep\", \"infinity\"]\n"))
    }

    @Test func aLayerKitIsCopiedOverWithItsEnvironment() {
        let file = ContainerImage.dockerfile(kits: kits("rust"))
        #expect(file.contains("FROM rust:1 AS rust-build"))
        #expect(file.contains("--from=rust-build "))
        #expect(!file.contains("--from=build "))
        #expect(file.contains("FROM scratch AS rust-out"))
        let final = file.components(separatedBy: "FROM ai-studio-base AS ai-studio\n").last ?? ""
        #expect(final.hasPrefix("COPY --from=rust-out / /\nENV RUSTUP_HOME=/usr/local/rustup"))
    }

    @Test func aDebianKitIsBuiltOnTheImage() {
        let file = ContainerImage.dockerfile(kits: kits("native", "swift"))
        #expect(file.contains("FROM ai-studio-base AS native-out"))
        #expect(file.contains("FROM native-out AS swift-out"))
        #expect(file.contains("ARG SWIFT_VERSION=6.4.3"))
        #expect(file.contains("FROM swift-out AS ai-studio\n"))
        #expect(!file.contains("COPY --from=swift-out"))
    }

    @Test func stagesNamedThroughAnArgKeepTheirKit() {
        let file = ContainerImage.dockerfile(kits: kits("java", "kotlin"))
        #expect(file.contains("FROM debian:trixie-slim AS kotlin-server-arm64"))
        #expect(file.contains("FROM kotlin-server-${TARGETARCH} AS kotlin-build"))
        // ARGs before a kit's first stage go to the top, where FROM lines see them.
        let top = file.components(separatedBy: "FROM debian:trixie-slim AS ai-studio-base").first ?? ""
        #expect(top.contains("ARG TARGETARCH"))
        #expect(file.contains("COPY --from=java-out / /\nENV JAVA_HOME="))
        #expect(file.contains("COPY --from=kotlin-out / /"))
    }

    @Test func heredocsStayWhole() {
        let file = ContainerImage.dockerfile(kits: kits("node"))
        #expect(file.contains("<<'SCRIPT' /usr/local/bin/typescript-language-server\n#!/bin/sh\nexec node /usr/local/lib/node_modules/typescript-language-server/lib/cli.mjs \"$@\"\nSCRIPT"))
    }

    @Test func everyKitJoins() {
        let file = ContainerImage.dockerfile(kits: SandboxKits.all)
        for kit in SandboxKits.all { #expect(file.contains(" AS \(kit.name)-out"), "\(kit.name)") }
        #expect(ContainerImage.tag(kits: []) != ContainerImage.tag(kits: kits("go")))
        #expect(ContainerImage.tag(kits: []).hasPrefix("ai-studio-sandbox:"))
    }

    private let project = Project(
        id: UUID(uuidString: "12345678-0000-0000-0000-000000000000")!, name: "My App",
        repositories: [ProjectRepository(name: "app", source: .folder(path: "/Users/me/app"), path: "/Users/me/app")],
        environment: .container(image: "")
    )

    @Test func aRepositoryIsMountedReadOnlyAndAFolderAsItIs() {
        let container = ProjectContainer(project: project)
        #expect(container.name == "ai-studio-my-app-123456")
        let arguments = container.runArguments(image: "ai-studio-sandbox:abc", folders: [
            (URL(filePath: "/Users/me/app/", directoryHint: .isDirectory), isRepository: true),
            (URL(filePath: "/Users/me/notes", directoryHint: .isDirectory), isRepository: false),
        ], defaults: SandboxDefaults())
        #expect(arguments == [
            "run", "--detach", "--name", "ai-studio-my-app-123456", "--cpus", "4", "--memory", "8G",
            "--mount", "type=bind,source=/Users/me/app,target=/ai-studio/origin/0,readonly",
            "--mount", "type=bind,source=/Users/me/notes,target=/Users/me/notes",
            "ai-studio-sandbox:abc",
        ])
        var own = project
        own.environment = .container(image: "ubuntu:24.04")
        #expect(ProjectContainer(project: own).runArguments(image: "ubuntu:24.04", folders: [], defaults: SandboxDefaults()).suffix(4) == ["--entrypoint", "sleep", "ubuntu:24.04", "infinity"])
    }

    @Test func throughTheGatewayOnItsNetwork() {
        let arguments = ProjectContainer(project: project).runArguments(image: "img", folders: [], defaults: SandboxDefaults(), gateway: ("192.168.128.1", 47_100))
        let joined = arguments.joined(separator: " ")
        #expect(joined.contains("--network ai-studio"))
        #expect(joined.contains("--env HTTPS_PROXY=http://192.168.128.1:47100") && joined.contains("--env NO_PROXY=localhost,127.0.0.1,192.168.128.1"))
        #expect(!ProjectContainer(project: project).runArguments(image: "img", folders: [], defaults: SandboxDefaults()).contains("--network"))
    }

    @Test func readsNetworksAndAContainersWayToTheMac() {
        let networks = ContainerNetworking.networks(inList: Data("""
            [{"configuration":{"mode":"hostOnly","name":"ai-studio"},"id":"ai-studio","status":{"ipv4Gateway":"192.168.128.1","ipv4Subnet":"192.168.128.0/24"}},
             {"configuration":{"mode":"nat","name":"default"},"id":"default","status":{"ipv4Gateway":"192.168.64.1","ipv4Subnet":"192.168.64.0/24"}}]
            """.utf8))
        #expect(networks == [ContainerNetworking.Network(name: "ai-studio", gateway: "192.168.128.1", subnet: "192.168.128.0/24", isHostOnly: true),
                             ContainerNetworking.Network(name: "default", gateway: "192.168.64.1", subnet: "192.168.64.0/24", isHostOnly: false)])
        let list = Data("""
            [{"configuration":{"id":"a"},"status":{"state":"stopped","networks":[]}},
             {"configuration":{"id":"b"},"status":{"state":"running","networks":[{"ipv4Address":"192.168.128.2/24","ipv4Gateway":"192.168.128.1","network":"ai-studio"}]}}]
            """.utf8)
        #expect(ContainerNetworking.gateway(of: "b", inList: list) == "192.168.128.1")
        #expect(ContainerNetworking.gateway(of: "a", inList: list) == nil)
    }

    @Test func listsContainersImagesAndDisk() {
        let containers = ContainerManager.containers(inList: Data("""
            [{"configuration":{"id":"buildkit","creationDate":"2026-12-04T20:10:02Z","image":{"reference":"ghcr.io/apple/container-builder-shim/builder:0.13.3"},
              "labels":{"com.apple.container.resource.role":"builder"},"networks":[{"network":"default"}],"resources":{"cpus":2,"memoryInBytes":2147483648}},
              "id":"buildkit","status":{"networks":[],"state":"stopped"}},
             {"configuration":{"id":"ai-studio-app-1","image":{"reference":"docker.io/library/ai-studio-sandbox:abc"},"labels":{},
              "networks":[{"network":"ai-studio"}],"resources":{"cpus":4,"memoryInBytes":8589934592}},
              "status":{"state":"running","networks":[{"ipv4Address":"192.168.128.2/24","ipv4Gateway":"192.168.128.1","network":"ai-studio"}]}}]
            """.utf8))
        #expect(containers.map(\.name) == ["ai-studio-app-1", "buildkit"])
        let app = containers[0]
        #expect(app.isRunning && app.usesGateway && app.address == "192.168.128.2" && app.cpus == 4 && app.memoryBytes == 8_589_934_592)
        #expect(app.imageTitle == "ai-studio-sandbox:abc")
        #expect(containers[1].isBuilder && !containers[1].isRunning && containers[1].createdAt != nil && !containers[1].usesGateway)

        let images = ContainerManager.images(inList: Data("""
            [{"configuration":{"name":"docker.io/library/debian:trixie-slim","creationDate":"2026-12-04T20:12:24Z"},"id":"x","variants":[{"size":30199541},{"size":10}]}]
            """.utf8))
        #expect(images == [ContainerManager.Image(name: "docker.io/library/debian:trixie-slim", size: 30_199_551, createdAt: images.first?.createdAt)])
        #expect(images[0].title == "debian:trixie-slim")

        let usage = ContainerManager.usage(in: Data(#"{"containers":{"active":0,"reclaimable":5,"sizeInBytes":9,"total":1},"images":{"active":1,"reclaimable":2,"sizeInBytes":3,"total":5}}"#.utf8))
        #expect(usage.map(\.type) == ["images", "containers"] && usage[1].reclaimable == 5 && usage[0].total == 5)
    }

    @Test func settingsSavedBeforeTheGatewayStillRead() throws {
        let old = Data(#"{"cpus":2,"memoryGiB":4,"allowedHosts":["a.io"],"deniedHosts":[],"environment":[]}"#.utf8)
        let defaults = try JSONDecoder().decode(SandboxDefaults.self, from: old)
        #expect(defaults.cpus == 2 && defaults.allowedHosts == ["a.io"] && defaults.containerNetwork == .gateway && !defaults.onlyAllowedHosts)
        #expect(defaults.gatewayPolicy == GatewayPolicy(allowed: ["a.io"]))
    }

    @Test func clonesKeepTheMacsOrigin() {
        let script = ProjectContainer.cloneScript([(0, "/Users/me/my app", "git@github.com:me/app.git"), (1, "/Users/me/lib", nil)])
        #expect(script == "sudo mkdir -p '/Users/me/my app' && sudo chown \"$(id -u):$(id -g)\" '/Users/me/my app' && git clone -q /ai-studio/origin/0 '/Users/me/my app'"
            + " && git -C '/Users/me/my app' remote set-url origin 'git@github.com:me/app.git'"
            + " && sudo mkdir -p '/Users/me/lib' && sudo chown \"$(id -u):$(id -g)\" '/Users/me/lib' && git clone -q /ai-studio/origin/1 '/Users/me/lib'")
    }

    @Test func statesFromTheList() {
        let list = Data("""
        [{"status": {"state": "running", "networks": []}, "id": "ai-studio-a-1", "configuration": {"id": "ai-studio-a-1"}},
         {"status": "stopped", "configuration": {"id": "ai-studio-b-2"}}]
        """.utf8)
        #expect(ProjectContainer.state(of: "ai-studio-a-1", inList: list) == .running)
        #expect(ProjectContainer.state(of: "ai-studio-b-2", inList: list) == .stopped)
        #expect(ProjectContainer.state(of: "other", inList: list) == .notCreated)
    }

    @Test func aContainerHostIsShellAndTerminal() {
        let host = ContainerHost(name: "box")
        #expect(host.arguments(for: "ls").prefix(4) == ["exec", "box", "sh", "-lc"])
        #expect(host.launch("node x.js", in: "/w").arguments.prefix(3) == ["exec", "--interactive", "box"])
        #expect(HostTerminal.shell(on: host, in: "/w")?.executable == "/bin/sh")
        #expect(ContainerHost.isStopped("Error: container box is not running"))
        #expect(!ContainerHost.isStopped("ls: no such file"))
    }
}

/// A real Apple container, end to end: AI Studio's image, a private clone of a repository, files and commands
/// inside, a commit brought back to the Mac as a bundle, the container removed. `STUDIO_CONTAINER_LIVE=1`; the
/// first run builds the image, which takes a while.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_CONTAINER_LIVE"] != nil), .serialized)
struct LiveAppleContainerTests {
    /// Made with the gateway, a container reaches the internet only through it: hosts it allows, not those it
    /// blocks, nothing straight; and an API's key is put in on the way, the container holding a placeholder.
    @Test(.timeLimit(.minutes(30)))
    func aContainerGoesOutOnlyThroughTheGateway() async throws {
        #expect(await AppleContainers.status() == .running)
        let folder = URL.temporaryDirectory.appending(path: "ais-gateway-\(UUID().uuidString.prefix(6))/app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let path = folder.path(percentEncoded: false).trimmingSuffix("/")
        let project = Project(name: "Gateway \(UUID().uuidString.prefix(4))",
                              repositories: [ProjectRepository(name: "app", source: .folder(path: path), path: path)],
                              environment: .container(image: ""))
        let container = ProjectContainer(project: project)
        try await container.create { print("·", $0) }
        defer { Task { try? await container.remove() } }
        let host = ContainerHost(name: container.name)
        let address = try #require(await ContainerNetworking.gateway(of: container.name))
        let port = try #require(ContainerGateway.shared.port)

        func status(_ url: String, _ options: String = "") async throws -> String {
            try await host.run("curl -s -o /dev/null -w '%{http_code}' --max-time 15 \(options) \(url) || true", in: "/", timeout: .seconds(120))
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(try await status("https://example.com") == "200")
        #expect(try await status("https://example.com", "--noproxy '*'") == "000")
        ContainerGateway.shared.update(policy: GatewayPolicy(denied: ["example.com"]))
        #expect(try await status("https://example.com") == "000")
        #expect(ContainerGateway.shared.requests.contains { $0.host == "example.com" && !$0.isAllowed })
        // sudo keeps the proxy.
        ContainerGateway.shared.update(policy: GatewayPolicy())
        let sudo = try await host.run("sudo sh -c 'echo $HTTPS_PROXY'", in: "/", timeout: .seconds(120))
        #expect(sudo.output.contains("http://\(address):\(port)"))
        // An API through its route: Anthropic answers 401 to a key that isn't one, so the request got there with
        // the key put in, not the placeholder.
        ContainerGateway.shared.setKey("sk-ant-not-a-real-key", placeholder: "ais-test-placeholder")
        let api = try await host.run("curl -s --max-time 30 http://\(address):\(port)/anthropic/v1/models -H 'x-api-key: ais-test-placeholder' -H 'anthropic-version: 2023-06-01'", in: "/", timeout: .seconds(120))
        #expect(api.output.contains("authentication_error"), "\(api.output)")
    }

    @Test(.timeLimit(.minutes(30)))
    func aContainerClonesWorksAndGivesItsCommitsBack() async throws {
        #expect(await AppleContainers.status() == .running)
        let folder = URL.temporaryDirectory.appending(path: "ais-container-\(UUID().uuidString.prefix(6))/my app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let path = folder.path(percentEncoded: false).trimmingSuffix("/")
        func git(_ arguments: String...) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/git", ["-C", path] + arguments, timeout: .seconds(120))
            #expect(result.status == 0, "\(arguments): \(result.output)")
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try "print('hi')\n".write(to: folder.appending(path: "main.py"), atomically: true, encoding: .utf8)
        _ = try await git("init", "-q", "-b", "main")
        _ = try await git("-c", "user.name=t", "-c", "user.email=t@example.com", "add", ".")
        _ = try await git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "first")
        _ = try await git("remote", "add", "origin", "https://example.com/me/app.git")

        let project = Project(name: "Live \(UUID().uuidString.prefix(4))",
                              repositories: [ProjectRepository(name: "app", source: .folder(path: path), path: path)],
                              environment: .container(image: ""))
        let container = ProjectContainer(project: project)
        try await container.create { print("·", $0) }
        do {
            #expect(try await container.state() == .running)
            let host = ProjectHosts.host(for: project)
            let inside = try await host.run("git log --oneline | wc -l; git remote get-url origin; whoami; python3 main.py", in: path, timeout: .seconds(120))
            #expect(inside.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } == ["1", "https://example.com/me/app.git", "agent", "hi"], "\(inside.output)")
            try await host.write(Data("print('changed')\n".utf8), to: "\(path)/main.py")
            #expect(String(decoding: try await host.read("\(path)/main.py"), as: UTF8.self) == "print('changed')\n")
            #expect(try await host.list(path).contains("main.py"))
            // The Mac's copy is untouched.
            #expect(try String(contentsOf: folder.appending(path: "main.py"), encoding: .utf8) == "print('hi')\n")
            let commit = try await host.run("git checkout -qb ai/live && git -c user.name=a -c user.email=a@example.com commit -qam change && git rev-parse HEAD", in: path, timeout: .seconds(120))
            #expect(commit.status == 0, "\(commit.output)")
            let bundle = try await container.bundle("ai/live", in: path)
            defer { try? FileManager.default.removeItem(at: bundle) }
            try await GitPublish.fetch("ai/live", fromRemote: bundle.path(percentEncoded: false), in: path, on: LocalHost())
            #expect(try await git("rev-parse", "ai/live") == commit.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init))
            // Stopped, it starts again for a command.
            try await container.stop()
            #expect(try await container.state() == .stopped)
            #expect(try await host.run("echo back", in: path, timeout: .seconds(120)).output.contains("back"))
        } catch {
            try? await container.remove()
            throw error
        }
        try await container.remove()
        #expect(try await container.state() == .notCreated)
    }
}
