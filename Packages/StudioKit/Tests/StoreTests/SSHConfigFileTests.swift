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

    @Test func singleHostIndexAgreesWithEditing() {
        let text = config + "\nHOST=cache\n  User root\nMatch host other\n# Host ignored"
        let names = SSHConfigFile.singleHostNames(in: text)
        for name in ["staging", "db", "replica", "cache", "other", "ignored"] {
            #expect(names.contains(name) == (SSHConfigFile.host(named: name, in: text) != nil))
        }
    }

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

/// Editing a server changes only what the sheet shows; the user's other options and other hosts stay as written.
@Test func editingAHostKeepsWhatTheSheetDoesntShow() {
    let config = """
    Host home
        HostName host.local
        User administrator
        ProxyJump bastion
        IdentityFile ~/.ssh/a
        IdentityFile ~/.ssh/b

    # build machine
    Host build
      HostName 10.0.0.5
    """
    let read = SSHConfigFile.host(named: "home", in: config)
    #expect(read == SSHConfigFile.Host(name: "home", address: "host.local", user: "administrator", identityFile: "~/.ssh/a"))
    var host = read!
    host.user = "admin"
    host.port = 2222
    let edited = SSHConfigFile.editing("home", to: host, in: config)
    #expect(edited == """
    Host home
        HostName host.local
        User admin
        ProxyJump bastion
        IdentityFile ~/.ssh/a
        IdentityFile ~/.ssh/b
        Port 2222

    # build machine
    Host build
      HostName 10.0.0.5
    """)
    host.name = "home2"
    host.identityFile = ""
    let renamed = SSHConfigFile.editing("home", to: host, in: config)
    #expect(renamed.hasPrefix("Host home2\n    HostName host.local\n    User admin\n    ProxyJump bastion\n    Port 2222\n"))
    #expect(!renamed.contains("IdentityFile ~/.ssh/a"))
}

/// A name sharing its Host line has no block of its own: it gets one, and the others keep theirs.
@Test func editingAHostThatSharesALineGivesItABlock() {
    let config = "Host a b\n  User x\n"
    #expect(SSHConfigFile.host(named: "a", in: config) == nil)
    let edited = SSHConfigFile.editing("a", to: SSHConfigFile.Host(name: "a", address: "1.2.3.4"), in: config)
    #expect(edited.hasPrefix("Host b\n  User x\n"))
    #expect(edited.hasSuffix("Host a\n  HostName 1.2.3.4\n"))
}

@Test func unreadableSSHConfigIsNeverReplaced() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "config")
    let bytes = Data([0xff, 0xff, 0xff])
    try bytes.write(to: file)
    #expect(throws: (any Error).self) { try SSHConfigFile.change({ _ in "new" }, at: file) }
    #expect(try Data(contentsOf: file) == bytes)
}
