import AgentKit
import CryptoKit
import Debugging
import Environments
import Foundation
import Running
import Store
import Testing

/// A real project's own debugging, as AI Studio does it, for checking on the user's projects without naming them here:
///
///     STUDIO_DEBUG_FOLDERS=/path/repo1:/path/repo2   the repositories, as the host sees them
///     STUDIO_DEBUG_SANDBOX=<sbx sandbox>             optional: debug there rather than on this Mac
///     STUDIO_DEBUG_SSH=<user@host>                   optional: or on that SSH host
///     STUDIO_DEBUG_CONTAINER=<name>                  optional: or in an Apple container of AI Studio's image made
///                                                    for the folders (kept for the next run; removed by hand)
///     STUDIO_DEBUG_NAME=<configuration>              optional: debug it (launch.json's or one found in the project)
///     STUDIO_DEBUG_BREAK=<file>:<line>               where it must stop, the file relative to the first repository
///     STUDIO_DEBUG_DEVICE=<flutter device>           optional, for a Flutter app
///     STUDIO_DEBUG_ARGS=<arg>|<arg>                  optional: more program arguments (`--web-browser-flag=--headless=new`)
///     STUDIO_DEBUG_SERVICES_IN=<sbx sandbox>         optional: an app debugged on this Mac reaches the project's
///                                                    services in that sandbox, as the localhost ports it names
///     STUDIO_DEBUG_FIRST=<task>                      optional: tasks.json's task to run first, as a preLaunchTask
///     STUDIO_DEBUG_POKE=<command>                    optional: run on the host until it stops (a request that reaches it)
///
/// Prints every configuration found; with a name, stops at the breakpoint and prints the stack and the locals.
@Suite struct ProjectLiveDebugTests {
    static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["STUDIO_DEBUG_FOLDERS"] != nil), .timeLimit(.minutes(240)))
    func aProjectsOwnConfigurationStops() async throws {
        let folders = Self.environment["STUDIO_DEBUG_FOLDERS"]!.split(separator: ":").map(String.init)
        var chosen: any ProjectHost = Self.environment["STUDIO_DEBUG_SANDBOX"].map { SandboxHost(name: $0) }
            ?? Self.environment["STUDIO_DEBUG_SSH"].map { SSHHost(host: $0) } ?? LocalHost()
        if let name = Self.environment["STUDIO_DEBUG_CONTAINER"] {
            // The same container each run: its project's id made from the name.
            let digest = Array(SHA256.hash(data: Data(name.utf8)))
            let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                 digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
            let project = Project(id: id, name: name, repositories: folders.map { ProjectRepository(name: ($0 as NSString).lastPathComponent, source: .folder(path: $0), path: $0) },
                                  environment: .container(image: ""))
            let container = ProjectContainer(project: project)
            switch try await container.state() {
            case .notCreated: try await container.create { print("·", $0) }
            case .running: break
            default: try await container.start()
            }
            print("== container \(container.name)")
            chosen = ContainerHost(name: container.name)
        }
        let host = chosen
        // As the project's page does: the sandbox kept running, or sbx stops it half a minute after a command.
        for sandbox in [Self.environment["STUDIO_DEBUG_SANDBOX"], Self.environment["STUDIO_DEBUG_SERVICES_IN"]].compactMap({ $0 }) {
            SandboxKeepAlive.shared.hold(sandbox)
        }
        defer { SandboxKeepAlive.shared.releaseAll() }
        // As the project's page does: an ignored `.vscode/` comes from this Mac into a sandbox's clone.
        if host is SandboxHost || host is ContainerHost {
            print("== brought: \(await WorkspaceSettings.bring(folders, to: host))")
            print("== private Go modules: \(await GoPrivateModules.bring(to: host))")
            print("== pub git packages: \(await PubGitPackages.bring(folders, to: host))")
        }
        var configurations: [DebugConfiguration] = []
        for folder in folders {
            if let data = try? await host.read((folder as NSString).appendingPathComponent(".vscode/launch.json")) {
                configurations += LaunchConfigurations.parse(String(decoding: data, as: UTF8.self), workspace: folder).configurations
            }
        }
        let runs = await RunDiscovery.discover(on: host, folders: folders)
        let found = await ProjectEntries.configurations(for: runs, on: host)
        print("== run configurations: \(runs.count)")
        for configuration in configurations { print("== launch.json: \(configuration.name) [\(configuration.type)]") }
        for configuration in found { print("== found: \(configuration.name) [\(configuration.type)]") }
        #expect(!configurations.isEmpty || !found.isEmpty)

        guard let name = Self.environment["STUDIO_DEBUG_NAME"] else { return }
        var configuration = try #require((configurations + found).first { $0.name == name }, "no configuration \(name)")
        if let device = Self.environment["STUDIO_DEBUG_DEVICE"] { configuration = configuration.on(flutterDevice: device) }
        if let extra = Self.environment["STUDIO_DEBUG_ARGS"], case .object(var fields) = configuration.arguments {
            let added = extra.split(separator: "|").map { JSONValue.string(String($0)) }
            fields["args"] = .array((fields["args"]?.arrayValue ?? []) + added)
            configuration = DebugConfiguration(name: configuration.name, type: configuration.type, request: configuration.request, arguments: .object(fields),
                                               preLaunchTask: configuration.preLaunchTask, workspace: configuration.workspace,
                                               prepare: configuration.prepare, background: configuration.background)
        }
        let place = try #require(Self.environment["STUDIO_DEBUG_BREAK"], "STUDIO_DEBUG_BREAK=<file>:<line>")
        let file = String(place[..<place.lastIndex(of: ":")!])
        let line = try #require(Int(place[place.index(after: place.lastIndex(of: ":")!)...]))
        // Relative to the first repository.
        let path = file.hasPrefix("/") ? file : (folders[0] as NSString).appendingPathComponent(file)

        // `STUDIO_DEBUG_FIRST=<task>`: tasks.json's task to run first, as the configuration's preLaunchTask runs it.
        if let label = Self.environment["STUDIO_DEBUG_FIRST"] {
            let task = try #require(runs.first { $0.source == .vscode && $0.name == label }, "no task \(label)")
            // As the project's Run does: the hosts the images' builds fetch from, let into a sandbox first.
            if let sandbox = host as? SandboxHost, DockerfileHosts.builds(task.script) {
                print("== allowed for the builds: \(await DockerfileHosts.allowForBuild(in: sandbox.name, folders: folders))")
            }
            if let sandbox = host as? SandboxHost, ForeignPlatforms.usesDocker(task.script) {
                print("== devices not made: \(await SandboxDevices.ensure(in: sandbox.name, folders: folders))")
                print("== emulated platforms: \(await ForeignPlatforms.prepare(in: sandbox.name, folders: folders))")
            }
            if let container = host as? ContainerHost, ForeignPlatforms.usesDocker(task.script) {
                print("== container's docker: \(await ContainerDocker.prepare(in: container, folders: folders))")
            }
            let begun = ContinuousClock.now
            var status: Int32 = -1
            var log = ""
            for await event in host.start(task.script, in: task.folder).events {
                switch event {
                case .output(let text): log += text
                case .exited(let code): status = code
                case .failed(let message): log += message
                }
            }
            print("== \(label): status \(status) after \(ContinuousClock.now - begun)")
            #expect(status == 0, "\(label): \(log.suffix(4000))")
            guard status == 0 else { return }
        }

        // As the project's Debug does for an app on a device of this Mac's.
        if host is LocalHost, configuration.request == "launch" {
            let services = Self.environment["STUDIO_DEBUG_SERVICES_IN"].map { SandboxHost(name: $0) as any ProjectHost }
            print("== localhost: \(await LocalhostBridge.prepare(texts: configuration.texts, device: configuration.arguments["deviceId"]?.stringValue, projectHost: services))")
            print("== forwarded: \(HostPortForwards.shared.ports)")
        }
        let started = ContinuousClock.now
        let session = try await DebugSession.start(configuration, on: host, onMac: host is LocalHost, breakpoints: [path: [line]])
        // `STUDIO_DEBUG_POKE=<command>`: run on the host every two seconds until it stops, such as a request that
        // reaches the breakpoint of a service the configuration attaches to.
        let poking = Self.environment["STUDIO_DEBUG_POKE"].map { poke in
            Task {
                try await Task.sleep(for: .seconds(3))
                while !Task.isCancelled {
                    _ = try? await host.run(poke, in: folders[0], timeout: .seconds(20))
                    try await Task.sleep(for: .seconds(2))
                }
            }
        }
        defer { poking?.cancel() }
        var thread: Int?
        var output = ""
        for await event in session.events {
            if Self.environment["STUDIO_DEBUG_VERBOSE"] != nil { print("== event \(event.name): \(String(describing: event.body).prefix(600))") }
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" {
                thread = event.body["threadId"]?.intValue
                break
            }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread, "never stopped: \(output.suffix(4000))")
        print("== stopped after \(ContinuousClock.now - started)")
        let frames = try await session.stackTrace(thread: stopped)
        for frame in frames.prefix(6) { print("== frame: \(frame.name) \(frame.path ?? "?"):\(frame.line)") }
        let top = try #require(frames.first)
        #expect(top.line == line && top.path?.hasSuffix((file as NSString).lastPathComponent) == true, "stopped at \(top.path ?? "?"):\(top.line)")
        for scope in try await session.scopes(frame: top.id).prefix(1) {
            for variable in try await session.variables(scope.reference).prefix(12) { print("== local: \(variable.name) = \(variable.value.prefix(80))") }
        }
        // `STUDIO_DEBUG_FETCH=<url>`: what this Mac gets there while the app is stopped, such as a page the bridge forwards.
        if let fetch = Self.environment["STUDIO_DEBUG_FETCH"].flatMap(URL.init(string:)) {
            let (data, response) = try await URLSession.shared.data(from: fetch)
            print("== fetched \(fetch): \((response as? HTTPURLResponse)?.statusCode ?? 0), \(data.count) bytes")
        }
        let stopping = ContinuousClock.now
        await session.stop()
        print("== stopped the session in \(ContinuousClock.now - stopping)")
    }
}
