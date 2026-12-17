import CryptoKit
import Foundation
@testable import Running
import Testing

/// A home folder of a test: `~/.docker` and Colima's folders as a test makes them.
final class FakeHome: @unchecked Sendable {
    let url: URL

    init() {
        // Short: socket paths have a limit.
        url = URL(filePath: "/tmp/ais-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func folder(_ path: String) -> URL {
        let folder = url.appending(path: path, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func write(_ text: String, to path: String) {
        let file = url.appending(path: path)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    func currentContext(_ name: String, in config: String = ".docker") {
        write("{\"currentContext\": \"\(name)\"}", to: "\(config)/config.json")
    }

    func context(_ name: String, host: String, in config: String = ".docker") {
        let digest = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        write("{\"Name\":\"\(name)\",\"Metadata\":{},\"Endpoints\":{\"docker\":{\"Host\":\"\(host)\",\"SkipTLSVerify\":false}}}",
              to: "\(config)/contexts/meta/\(digest)/meta.json")
    }

    func colimaSocket(_ profile: String, in colima: String = ".colima") -> String {
        url.appending(path: "\(colima)/\(profile)/docker.sock").path(percentEncoded: false)
    }

    func target(_ profile: String, in colima: String = ".colima") -> ColimaTarget {
        ColimaTarget(home: url.appending(path: colima, directoryHint: .isDirectory).standardizedFileURL, profile: profile)
    }
}

@Suite struct DockerEndpointResolverTests {
    func engine(_ command: String, env: [String: String] = [:], script: [String: ScriptValue] = [:], home: FakeHome) throws -> DockerEngine {
        let invocation = try #require(DockerScript.analyze(command, environment: script).invocations.first)
        return DockerEndpointResolver.resolve(invocation, environment: env, home: home.url)
    }

    @Test func withNothingSetItIsTheDefaultSocket() throws {
        let home = FakeHome()
        #expect(try engine("docker ps", home: home) == .other)
    }

    @Test func dockerHostOnAColimaSocketIsThatProfile() throws {
        let home = FakeHome()
        let socket = home.colimaSocket("default")
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(socket)"], home: home) == .colima(home.target("default")))
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.colimaSocket("dev"))"], home: home) == .colima(home.target("dev")))
    }

    @Test func dockerHostOfOtherKindsIsNotColima() throws {
        let home = FakeHome()
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "tcp://127.0.0.1:2375"], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "ssh://me@server"], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.orbstack/run/docker.sock"], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.colima/default/other.sock"], home: home) == .other)
        // Not one level under Colima's home.
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.colima/a/b/docker.sock"], home: home) == .other)
        // Lima's own folder is no profile.
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.colima/_lima/docker.sock"], home: home) == .other)
    }

    @Test func theRunConfigurationsEnvironmentBeatsTheProcesss() throws {
        let home = FakeHome()
        let colima = "unix://\(home.colimaSocket("default"))"
        // The step's DOCKER_HOST wins over the app's.
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "tcp://h:1"], script: ["DOCKER_HOST": .value(colima)], home: home) == .colima(home.target("default")))
        #expect(try engine("docker ps", env: ["DOCKER_HOST": colima], script: ["DOCKER_HOST": .value("tcp://h:1")], home: home) == .other)
        // An empty value unsets it.
        #expect(try engine("docker ps", env: ["DOCKER_HOST": colima], script: ["DOCKER_HOST": .value("")], home: home) == .other)
        // Inline in the command beats both.
        #expect(try engine("DOCKER_HOST=\(colima) docker ps", env: ["DOCKER_HOST": "tcp://h:1"], script: ["DOCKER_HOST": .value("tcp://h:2")], home: home) == .colima(home.target("default")))
    }

    @Test func dockerHostBeatsContextAndContextBeatsTheCurrentOne() throws {
        let home = FakeHome()
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.context("other", host: "tcp://h:1")
        home.currentContext("colima")
        // The current context.
        #expect(try engine("docker ps", home: home) == .colima(home.target("default")))
        // DOCKER_CONTEXT beats it.
        #expect(try engine("docker ps", env: ["DOCKER_CONTEXT": "other"], home: home) == .other)
        // DOCKER_HOST beats DOCKER_CONTEXT.
        #expect(try engine("docker ps", env: ["DOCKER_CONTEXT": "colima", "DOCKER_HOST": "tcp://h:2"], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_CONTEXT": "other", "DOCKER_HOST": "unix://\(home.colimaSocket("default"))"], home: home) == .colima(home.target("default")))
    }

    @Test func aContextOfAnotherProfileGivesTheFolderNotTheContextsName() throws {
        let home = FakeHome()
        home.context("colima-dev", host: "unix://\(home.colimaSocket("dev"))")
        home.currentContext("colima-dev")
        #expect(try engine("docker ps", home: home) == .colima(home.target("dev")))
    }

    @Test func theDefaultContextIsTheEnvironmentsHostOrTheDefaultSocket() throws {
        let home = FakeHome()
        home.currentContext("default")
        #expect(try engine("docker ps", home: home) == .other)
        #expect(try engine("docker --context default ps", env: ["DOCKER_HOST": "unix://\(home.colimaSocket("default"))"], home: home) == .colima(home.target("default")))
    }

    @Test func dockerConfigMovesTheConfigFolder() throws {
        let home = FakeHome()
        home.context("colima", host: "unix://\(home.colimaSocket("default"))", in: "cfg")
        home.currentContext("colima", in: "cfg")
        #expect(try engine("docker ps", home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_CONFIG": home.url.appending(path: "cfg").path], home: home) == .colima(home.target("default")))
        #expect(try engine("docker ps", script: ["DOCKER_CONFIG": .value(home.url.appending(path: "cfg").path)], home: home) == .colima(home.target("default")))
    }

    @Test func aContextWithoutMetadataIsAmbiguousAndANonColimaOneIsNot() throws {
        let home = FakeHome()
        home.currentContext("gone")
        #expect(try engine("docker ps", home: home) == .ambiguous)
        home.context("desktop-linux", host: "unix://\(home.url.path)/.docker/run/docker.sock")
        home.currentContext("desktop-linux")
        #expect(try engine("docker ps", home: home) == .other)
        home.context("remote", host: "ssh://me@server")
        #expect(try engine("docker --context remote ps", home: home) == .other)
    }

    @Test func colimaHomeMovesColimasFolder() throws {
        let home = FakeHome()
        let moved = home.folder("elsewhere")
        let inMoved = "unix://\(moved.path)/default/docker.sock"
        // With COLIMA_HOME, the socket in it is Colima's, one in ~/.colima isn't.
        #expect(try engine("docker ps", env: ["DOCKER_HOST": inMoved, "COLIMA_HOME": moved.path], home: home)
                == .colima(ColimaTarget(home: moved.standardizedFileURL, profile: "default")))
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.colimaSocket("default"))", "COLIMA_HOME": moved.path], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": inMoved], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": inMoved], script: ["COLIMA_HOME": .value(moved.path)], home: home)
                == .colima(ColimaTarget(home: moved.standardizedFileURL, profile: "default")))
    }

    @Test func colimaInTheConfigFolderIsFoundToo() throws {
        let home = FakeHome()
        let socket = home.colimaSocket("default", in: ".config/colima")
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(socket)"], home: home) == .colima(home.target("default", in: ".config/colima")))
    }

    @Test func flagsOfTheCommandBeatTheEnvironment() throws {
        let home = FakeHome()
        let colima = "unix://\(home.colimaSocket("default"))"
        home.context("colima", host: colima)
        home.context("other", host: "tcp://h:1")
        #expect(try engine("docker -H \(colima) ps", env: ["DOCKER_HOST": "tcp://h:1"], home: home) == .colima(home.target("default")))
        #expect(try engine("docker -H tcp://h:1 ps", env: ["DOCKER_HOST": colima], home: home) == .other)
        #expect(try engine("docker --context colima ps", env: ["DOCKER_HOST": "tcp://h:1", "DOCKER_CONTEXT": "other"], home: home) == .colima(home.target("default")))
        #expect(try engine("docker --context other compose up", env: ["DOCKER_HOST": colima], home: home) == .other)
        // Both flags contradict each other: docker refuses.
        #expect(try engine("docker -H \(colima) --context colima ps", home: home) == .ambiguous)
    }

    @Test func somethingTheShellFillsInIsAmbiguous() throws {
        let home = FakeHome()
        #expect(try engine("docker -H \"$ENGINE\" ps", home: home) == .ambiguous)
        #expect(try engine("DOCKER_HOST=$X docker ps", home: home) == .ambiguous)
        #expect(try engine("docker ps", script: ["DOCKER_HOST": .dynamic], home: home) == .ambiguous)
    }

    @Test func aLinkToAColimaSocketIsThatProfile() throws {
        let home = FakeHome()
        _ = home.folder(".colima/default")
        let link = home.url.appending(path: "run/docker.sock")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The socket isn't there (Colima is stopped): the link dangles.
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: home.colimaSocket("default"))
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(link.path)"], home: home) == .colima(home.target("default")))
    }

    @Test func aProfileNameColimaWouldTakeAsAnOptionIsNoProfile() throws {
        let home = FakeHome()
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.colima/-x/docker.sock"], home: home) == .other)
        #expect(try engine("docker ps", env: ["DOCKER_HOST": "unix://\(home.url.path)/.colima/a b/docker.sock"], home: home) == .other)
    }
}

@Suite struct DockerAutostartTests {
    func step(_ command: String, env: [String: String] = [:]) -> RunConfiguration.Step {
        .init(command: command, folder: "/tmp", environment: env)
    }

    @Test func aColimaProfileOfAFolderThatIsThereIsATarget() {
        let home = FakeHome()
        _ = home.folder(".colima/default")
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.currentContext("colima")
        #expect(DockerAutostart.targets(for: [step("docker compose up")], environment: [:], home: home.url) == [home.target("default")])
    }

    @Test func aProfileWithoutItsFolderIsLeftAloneForStartingItWouldCreateOne() {
        let home = FakeHome()
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.currentContext("colima")
        #expect(DockerAutostart.targets(for: [step("docker ps")], environment: [:], home: home.url).isEmpty)
    }

    @Test func noDockerNoTarget() {
        let home = FakeHome()
        _ = home.folder(".colima/default")
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.currentContext("colima")
        #expect(DockerAutostart.targets(for: [step("npm run dev"), step("echo docker ps")], environment: [:], home: home.url).isEmpty)
        #expect(DockerAutostart.targets(for: [step("docker --version"), step("docker compose config")], environment: [:], home: home.url).isEmpty)
    }

    @Test func eachProfileOnceAcrossStepsAndAStepsExportsStayInIt() {
        let home = FakeHome()
        _ = home.folder(".colima/default")
        _ = home.folder(".colima/dev")
        let dev = "unix://\(home.colimaSocket("dev"))"
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.currentContext("colima")
        let steps = [step("docker build ."), step("docker compose up"), step("docker ps", env: ["DOCKER_HOST": dev]), step("docker ps")]
        #expect(DockerAutostart.targets(for: steps, environment: [:], home: home.url) == [home.target("default"), home.target("dev")])
        // Each step runs in a subshell of its own: the first's DOCKER_HOST isn't the second's, which goes to the
        // current context's engine.
        let apart = [step("docker ps", env: ["DOCKER_HOST": "tcp://h:2375"]), step("docker compose up")]
        #expect(DockerAutostart.targets(for: apart, environment: [:], home: home.url) == [home.target("default")])
        let exported = [step("export DOCKER_HOST=\(dev)"), step("docker ps")]
        #expect(DockerAutostart.targets(for: exported, environment: [:], home: home.url) == [home.target("default")])
    }

    @Test func theAppsEnvironmentCountsToo() {
        let home = FakeHome()
        _ = home.folder(".colima/dev")
        #expect(DockerAutostart.targets(for: [step("docker ps")], environment: ["DOCKER_HOST": "unix://\(home.colimaSocket("dev"))"], home: home.url) == [home.target("dev")])
    }

    @Test func aScriptThatStartsColimaOrSwitchesContextIsLeftAlone() {
        let home = FakeHome()
        _ = home.folder(".colima/default")
        home.context("colima", host: "unix://\(home.colimaSocket("default"))")
        home.currentContext("colima")
        #expect(DockerAutostart.targets(for: [step("colima start && docker compose up")], environment: [:], home: home.url).isEmpty)
        #expect(DockerAutostart.targets(for: [step("docker context use colima"), step("docker ps")], environment: [:], home: home.url).isEmpty)
    }

    @Test func aStepsDockerHostInTheCommandBeatsTheStepsEnvironment() {
        let home = FakeHome()
        _ = home.folder(".colima/dev")
        let dev = "unix://\(home.colimaSocket("dev"))"
        #expect(DockerAutostart.targets(for: [step("DOCKER_HOST=tcp://h:1 docker ps", env: ["DOCKER_HOST": dev])], environment: [:], home: home.url).isEmpty)
        #expect(DockerAutostart.targets(for: [step("docker ps", env: ["DOCKER_HOST": "${ENGINE}"])], environment: [:], home: home.url).isEmpty)
    }
}
