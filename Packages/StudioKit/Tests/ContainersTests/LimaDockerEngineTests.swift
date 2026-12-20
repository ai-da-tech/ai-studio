import CryptoKit
import Foundation
import Synchronization
import Testing
import Updates
@testable import Containers

/// limactl as a script of answers: what it was asked, and what it says.
final class FakeRunner: CommandRunning {
    let calls = Mutex<[[String]]>([])
    let answer: @Sendable ([String]) -> (Int32, String)

    init(answer: @escaping @Sendable ([String]) -> (Int32, String)) { self.answer = answer }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             line: (@Sendable (String) -> Void)?) async throws -> (status: Int32, output: String) {
        #expect(environment["LIMA_HOME"]?.hasSuffix("/lima") == true)
        calls.withLock { $0.append(arguments) }
        let (status, output) = answer(arguments)
        output.split(separator: "\n").forEach { line?(String($0)) }
        return (status, output)
    }
}

@Suite struct LimaDockerEngineTests {
    /// A Lima that looks installed, in a folder of its own.
    static func installedLima() throws -> (ReleaseTool, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "lima-engine-\(UUID().uuidString.prefix(8))")
        let folder = root.appending(path: "tools")
        try FileManager.default.createDirectory(at: folder.appending(path: "v2.3.0/bin"), withIntermediateDirectories: true)
        let program = folder.appending(path: "v2.3.0/bin/limactl")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
        try Data("v2.3.0".utf8).write(to: folder.appending(path: "current"))
        return (LimaDockerEngine.tool(in: folder), root)
    }

    @Test func readsTheMachinesStateFromLimasList() {
        let list = #"{"name":"other","status":"Running"}"# + "\n" + #"{"name":"docker","status":"Stopped","dir":"/x"}"#
        #expect(LimaDockerEngine.state(of: "docker", in: list) == .stopped)
        #expect(LimaDockerEngine.state(of: "docker", in: #"{"name":"docker","status":"Running"}"#) == .running)
        #expect(LimaDockerEngine.state(of: "docker", in: "") == .notCreated)
        #expect(LimaDockerEngine.state(of: "docker", in: #"{"name":"docker","status":"Broken"}"#) == .failed("The machine is Broken."))
    }

    /// On a Mac with SME but not SVE the machine's kernel starts without SME: set once, then started again.
    @Test func aKernelWithSMEIsStartedAgainWithoutIt() async throws {
        let (lima, root) = try Self.installedLima()
        defer { try? FileManager.default.removeItem(at: root) }
        let hidden = Mutex(false)
        let runner = FakeRunner { arguments in
            switch arguments.first {
            case "list": return (0, #"{"name":"docker","status":"Stopped"}"#)
            case "shell" where arguments.contains("/proc/cmdline"): return (hidden.withLock { $0 } ? 0 : 1, "")
            case "shell":
                hidden.withLock { $0 = true }
                return (0, "Generating grub configuration file ...")
            default: return (0, "")
            }
        }
        let engine = LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), runner: runner, hidesSME: true)
        let heard = Mutex<[String]>([])
        let resources = EngineResources(cpus: 4, memoryGiB: 8, diskGiB: 100)
        try await engine.start(resources) { line in heard.withLock { $0.append(line) } }
        let calls = runner.calls.withLock { $0 }.filter { $0.first != "list" }
        #expect(calls.map { $0.first ?? "" } == ["start", "shell", "shell", "stop", "start"])
        #expect(calls[2] == ["shell", "docker", "--", "sudo", "sh", "-c", LimaDockerEngine.noSMEScript])
        #expect(LimaDockerEngine.noSMEScript.contains(#"GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT arm64.nosme""#))
        #expect(LimaDockerEngine.noSMEScript.hasSuffix("> /etc/default/grub.d/60-ai-studio-nosme.cfg && update-grub"))
        #expect(heard.withLock { $0 }.contains { $0.hasPrefix("Turning SME off") })
        // Once set, a start only looks.
        runner.calls.withLock { $0 = [] }
        try await engine.start(resources) { _ in }
        #expect(runner.calls.withLock { $0 }.filter { $0.first != "list" }.map { $0.first ?? "" } == ["start", "shell"])
        // An x86_64 machine has no SME to hide.
        #expect(!LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), machine: .intel, runner: runner, hidesSME: true).hidesSME)
    }

    @Test func theFirstStartMakesTheMachineAndLaterOnesStartIt() async throws {
        let (lima, root) = try Self.installedLima()
        defer { try? FileManager.default.removeItem(at: root) }
        let created = Mutex(false)
        let runner = FakeRunner { arguments in
            switch arguments.first {
            case "list": return (0, created.withLock { $0 } ? #"{"name":"docker","status":"Stopped"}"# : "")
            case "start":
                created.withLock { $0 = true }
                return (0, #"time="2026-12-05" level=info msg="Downloading the image (ubuntu-24.04)""#)
            default: return (0, "")
            }
        }
        let engine = LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), runner: runner)
        #expect(await engine.state() == .notCreated)
        let heard = Mutex<[String]>([])
        let resources = EngineResources(cpus: 4, memoryGiB: 8, diskGiB: 100)
        try await engine.start(resources) { line in heard.withLock { $0.append(line) } }
        try await engine.start(resources) { _ in }
        let starts = runner.calls.withLock { $0.filter { $0.first == "start" } }
        #expect(starts[0].contains("template:docker-rootful") && starts[0].contains("--vm-type=vz") && starts[0].contains("--rosetta"))
        #expect(starts[0].contains("--memory=8") && starts[0].contains("--mount-writable"))
        #expect(starts[1] == ["start", "--tty=false", "docker"])
        #expect(heard.withLock { $0 } == ["Downloading the image (ubuntu-24.04)"])
        #expect(engine.socket.path(percentEncoded: false).hasSuffix("lima/docker/sock/docker.sock"))
    }

    @Test func withoutLimaItSaysSo() async {
        let engine = LimaDockerEngine(lima: LimaDockerEngine.tool(in: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())")),
                                      runner: FakeRunner { _ in (0, "") })
        #expect(await engine.state() == .notInstalled)
    }

    @Test func pluginAssetsAreThoseOfTheirReleases() {
        #expect(DockerPlugins.buildx().assetName("v0.39.1") == "buildx-v0.39.1.darwin-arm64")
        #expect(DockerPlugins.compose().assetName("v5.8.1") == "docker-compose-darwin-aarch64")
        #expect(LimaDockerEngine.tool().assetName("v2.3.0") == "lima-2.3.0-Darwin-arm64.tar.gz")
    }

    @Test func theX86MachineIsQEMUsWithoutRosetta() {
        let resources = EngineResources(cpus: 4, memoryGiB: 4, diskGiB: 60)
        let arguments = LimaDockerEngine.startArguments(instance: "docker-amd64", creating: true, resources: resources, machine: .intel)
        #expect(arguments.contains("--vm-type=qemu") && arguments.contains("--arch=x86_64") && arguments.contains("--mount-type=9p"))
        #expect(!arguments.contains("--rosetta") && arguments.contains("--name=docker-amd64") && arguments.last == "template:docker-rootful")
        #expect(LimaDockerEngine.Machine.intel.instance == "docker-amd64" && LimaDockerEngine.Machine.intel.architecture == "amd64")
    }

    @Test func theX86GuestAgentComesFromTheReleasesExtraArchive() async throws {
        let (lima, root) = try Self.installedLima()
        defer { try? FileManager.default.removeItem(at: root) }
        // The archive as Lima releases it: ./share/lima/lima-guestagent.Linux-x86_64.gz among others.
        let staging = root.appending(path: "staging/share/lima")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("agent".utf8).write(to: staging.appending(path: "lima-guestagent.Linux-x86_64.gz"))
        try Data("other".utf8).write(to: staging.appending(path: "lima-guestagent.Linux-riscv64.gz"))
        let archive = root.appending(path: "agents.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path(percentEncoded: false), "-C", root.appending(path: "staging").path(percentEncoded: false), "./share"]
        try tar.run()
        tar.waitUntilExit()
        let bytes = try Data(contentsOf: archive)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let name = "lima-additional-guestagents-2.3.0-Darwin-arm64.tar.gz"
        let release: [String: Any] = ["tag_name": "v2.3.0", "assets": [
            ["name": "lima-additional-guestagents-2.3.0-Darwin-x86_64.tar.gz", "browser_download_url": "https://example.invalid/x86", "digest": "sha256:" + String(repeating: "0", count: 64)],
            ["name": name, "browser_download_url": "https://example.invalid/\(name)", "digest": "sha256:\(sha)"],
        ]]
        #expect(LimaDockerEngine.guestAgents(in: release, tag: "v2.3.0")?.sha256 == sha)
        let json = try JSONSerialization.data(withJSONObject: release)
        let engine = LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), machine: .intel, runner: FakeRunner { _ in (0, "") })
        let asked = Mutex<[String]>([])
        try await engine.installGuestAgent { request in
            let url = request.url!
            asked.withLock { $0.append(url.absoluteString) }
            return (url.host() == "api.github.com" ? json : bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(asked.withLock { $0 } == ["https://api.github.com/repos/lima-vm/lima/releases/tags/v2.3.0", "https://example.invalid/\(name)"])
        let agent = try #require(engine.guestAgent)
        #expect(agent.path(percentEncoded: false).hasSuffix("v2.3.0/share/lima/lima-guestagent.Linux-x86_64.gz"))
        #expect(try String(contentsOf: agent, encoding: .utf8) == "agent")
        #expect(!FileManager.default.fileExists(atPath: agent.deletingLastPathComponent().appending(path: "lima-guestagent.Linux-riscv64.gz").path(percentEncoded: false)))
    }
}

extension LimaDockerEngineTests {
    @Test(arguments: [LimaDockerEngine.Machine.appleSilicon, .intel])
    func quitStopsOnlyTheSelectedMachineAndRetries(_ machine: LimaDockerEngine.Machine) async throws {
        let (lima, root) = try Self.installedLima()
        defer { try? FileManager.default.removeItem(at: root) }
        let attempts = Mutex(0)
        let runner = FakeRunner { args in
            if args == ["list", "--json"] {
                let status = attempts.withLock { $0 < 2 ? "Running" : "Stopped" }
                return (0, "{\"name\":\"\(machine.instance)\",\"status\":\"\(status)\"}")
            }
            #expect(args == ["stop", machine.instance])
            return attempts.withLock { count in
                count += 1
                return count == 1 ? (1, "busy") : (0, "")
            }
        }
        let engine = LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), machine: machine, runner: runner)
        #expect(await engine.stopForStudioQuit())
        #expect(await engine.stopForStudioQuit())
        #expect(attempts.withLock { $0 } == 2)
    }
}
