import Foundation
import Store
import Testing

@Suite struct SSHConfigFileTests {
    let config = """
    Host *
      ServerAliveInterval 30

    # Staging
    Host staging
      HostName 10.0.0.5
      User root

    Host db replica
      HostName 10.0.0.6
    """

    @Test func aHostIsAddedAtTheEnd() {
        let added = SSHConfigFile.adding(.init(name: "k2", address: "10.198.34.34", user: "root", port: 2222, identityFile: "~/.ssh/id_k2"), to: config)
        #expect(added.hasSuffix("\n\nHost k2\n  HostName 10.198.34.34\n  User root\n  Port 2222\n  IdentityFile ~/.ssh/id_k2\n"))
        #expect(added.hasPrefix(config))
        #expect(SSHConfigFile.adding(.init(name: "a", address: "h"), to: "") == "Host a\n  HostName h\n")
        #expect(ProjectSetupCatalog.sshHostDetails(config: added)["k2"]?.port == 2222)
    }

    @Test func aHostIsRemovedWithItsComments() {
        let removed = SSHConfigFile.removing("staging", from: config)
        #expect(!removed.contains("staging") && !removed.contains("# Staging") && !removed.contains("10.0.0.5"))
        #expect(removed.contains("Host *\n  ServerAliveInterval 30\n\nHost db replica"))
        // A Host line naming others too keeps them.
        let one = SSHConfigFile.removing("replica", from: config)
        #expect(one.contains("Host db\n  HostName 10.0.0.6"))
    }

    @Test func namesAreChecked() {
        #expect(SSHConfigFile.Host(name: "", address: "h").problem != nil)
        #expect(SSHConfigFile.Host(name: "a b", address: "h").problem != nil)
        #expect(SSHConfigFile.Host(name: "web*", address: "h").problem != nil)
        #expect(SSHConfigFile.Host(name: "web", address: "h", port: 70000).problem != nil)
        #expect(SSHConfigFile.Host(name: "web", address: "10.0.0.1", port: 22).problem == nil)
    }

    @Test func theFileIsKeptPrivateWithABackup() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString)")
        let url = folder.appending(path: "config")
        defer { try? FileManager.default.removeItem(at: folder) }
        try SSHConfigFile.change({ SSHConfigFile.adding(.init(name: "a", address: "h"), to: $0) }, at: url)
        try SSHConfigFile.change({ SSHConfigFile.removing("a", from: $0) }, at: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        #expect(try String(contentsOf: url.appendingPathExtension("ai-studio-backup"), encoding: .utf8).contains("Host a"))
    }
}
