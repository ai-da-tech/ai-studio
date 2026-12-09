@testable import Environments
import Foundation
import Store
import Testing

@Suite struct RemoteCheckoutTests {
    @Test func pathsForTheHost() {
        #expect(RemoteCheckout.shellPath("~/src/a b") == "\"$HOME\"/'src/a b'")
        #expect(RemoteCheckout.shellPath("/opt/x") == "'/opt/x'")
        #expect(RemoteCheckout.pushAddress(host: "me@box", path: "~/src/x") == "me@box:src/x")
        #expect(RemoteCheckout.pushAddress(host: "box", path: "/srv/x") == "box:/srv/x")
    }

    /// A folder on this Mac pushed to `SSH_LIVE_HOST`, then removed there.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"] != nil))
    func pushesAFolderToTheHost() async throws {
        let host = SSHHost(host: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"]!)
        #expect(try await !RemoteCheckout.check(host).isEmpty)
        let folder = FileManager.default.temporaryDirectory.appending(path: "checkout-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "привет\n".write(to: folder.appending(path: "hello.txt"), atomically: true, encoding: .utf8)
        let local = LocalHost()
        let setup = try await local.run("git init -q -b main && git add . && git -c user.name=t -c user.email=t@t commit -qm one && git remote add origin https://example.com/x.git", in: folder.path(percentEncoded: false), timeout: .seconds(120))
        #expect(setup.status == 0, "\(setup.output)")
        let path = "~/ais-checkout-\(UUID().uuidString.prefix(8))"
        let repository = ProjectRepository(name: "x", source: .folder(path: folder.path(percentEncoded: false)), path: path)
        do {
            try await RemoteCheckout.prepare(repository, at: path, on: host) { _ in }
            let check = try await host.run("cat \(RemoteCheckout.shellPath(path))/hello.txt && git -C \(RemoteCheckout.shellPath(path)) remote get-url origin && git -C \(RemoteCheckout.shellPath(path)) branch --show-current", in: ".", timeout: .seconds(120))
            #expect(check.output == "привет\nhttps://example.com/x.git\nmain\n")
            // A second time it is already there.
            try await RemoteCheckout.prepare(repository, at: path, on: host) { _ in }
        } catch {
            Issue.record(error)
        }
        _ = try await host.run("rm -rf \(RemoteCheckout.shellPath(path))", in: ".", timeout: .seconds(120))
    }
}

@Suite struct SSHLoginTests {
    @Test func optionsForEachWayIn() {
        let config = SSHHost(host: "box")
        #expect(config.options.contains("BatchMode=yes") && !config.options.contains("-l"))
        #expect(config.environment.isEmpty)

        let key = SSHHost(host: "10.0.0.5", login: SSHLogin(user: "admin", port: 2222, method: .key, keyFile: "~/.ssh/id_box"))
        let options = key.options.joined(separator: " ")
        #expect(options.contains("-l admin -p 2222 -i \(NSHomeDirectory())/.ssh/id_box -o IdentitiesOnly=yes"))

        let password = SSHHost(host: "10.0.0.5", login: SSHLogin(user: "admin", method: .password), password: "s3cret")
        #expect(password.options.contains("BatchMode=no"))
        #expect(password.environment["AIS_SSH_PASSWORD"] == "s3cret")
        #expect(password.environment["SSH_ASKPASS_REQUIRE"] == "force")
        #expect(!password.options.joined().contains("s3cret"))
    }

    @Test func passwordAccountNamesTheConnection() {
        #expect(SSHLogin(user: "admin", method: .password).passwordAccount(host: "box") == "ssh-password:admin@box:22")
    }

    /// The old form of a project's SSH environment still reads.
    @Test func oldEnvironmentDecodes() throws {
        let old = try JSONDecoder().decode(ProjectEnvironment.self, from: Data(#"{"ssh":{"host":"build-mac"}}"#.utf8))
        #expect(old == .ssh(host: "build-mac"))
    }

    @Test func askpassPrintsThePassword() async throws {
        let helper = try #require(SSHAskpass.helper)
        let result = try await LocalHost().run("AIS_SSH_PASSWORD='p w' '\(helper)'", in: "/tmp", timeout: .seconds(10))
        #expect(result.output == "p w\n")
    }
}
