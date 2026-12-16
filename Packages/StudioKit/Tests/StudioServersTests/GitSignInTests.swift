import Foundation
@testable import StudioServers
import Testing

@Suite struct GitSignInTests {
    @Test func remotesOfEveryKindNameTheirHost() {
        #expect(GitSignIn.host(ofRemote: "https://gitlab.example.com/base/app") == "gitlab.example.com")
        #expect(GitSignIn.host(ofRemote: "https://me@GitLab.Example.com:8443/a/b.git") == "gitlab.example.com")
        #expect(GitSignIn.host(ofRemote: "ssh://git@git.example.org:2222/a/b.git") == "git.example.org")
        #expect(GitSignIn.host(ofRemote: "git@gitlab.example.com:group/app.git") == "gitlab.example.com")
        #expect(GitSignIn.host(ofRemote: "/Users/me/bare.git") == nil)
        let config = """
        [remote "origin"]
        \turl = https://gitlab.example.com/base/app
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        [remote "mirror"]
        \turl = git@github.com:me/app.git
        """
        #expect(GitSignIn.hosts(inGitConfig: config) == ["gitlab.example.com", "github.com"])
    }

    /// The project's folder with repositories under it, as the server is started in: the most used host that
    /// isn't another forge is the project's GitLab.
    @Test func theProjectsGitLabIsFoundUnderItsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gitsignin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func repository(_ path: String, _ remote: String) throws {
            let git = root.appending(path: path).appending(path: ".git")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            try "[remote \"origin\"]\n\turl = \(remote)\n".write(to: git.appending(path: "config"), atomically: true, encoding: .utf8)
        }
        try repository("backend/shine", "https://gitlab.example.com/base/shine")
        try repository("frontend/web", "git@gitlab.example.com:base/web.git")
        try repository("tools/fork", "https://github.com/me/fork")
        try repository("node_modules/dep", "https://elsewhere.example.net/dep")
        #expect(GitSignIn.remoteHosts(around: root) == ["gitlab.example.com", "github.com"])
        #expect(GitSignIn.gitLabHost(around: root) == "gitlab.example.com")
        #expect(GitSignIn.gitLabHost(around: root.appending(path: "tools")) == nil)
    }

    /// Started outside a project — from / or the home folder — nothing is searched.
    @Test func notAProjectsFolderIsntSearched() {
        #expect(GitSignIn.remoteHosts(around: URL(filePath: "/")).isEmpty)
        #expect(GitSignIn.remoteHosts(around: FileManager.default.homeDirectoryForCurrentUser).isEmpty)
        #expect(GitSignIn.remoteHosts(around: FileManager.default.homeDirectoryForCurrentUser.deletingLastPathComponent()).isEmpty)
    }

    @Test func gitsAnswerGivesItsPassword() {
        #expect(GitSignIn.password(inCredential: "protocol=https\nhost=h\nusername=me\npassword=glpat-x\n") == "glpat-x")
        #expect(GitSignIn.password(inCredential: "protocol=https\nhost=h\n") == nil)
    }

    /// The token first; turned down, git's sign-in for the host, asked of git once; turned down too, git's for the
    /// project's own GitLab; and the reason names every one.
    @Test func theTokenThenGitsSignInThenTheProjectsGitLab() {
        let asked = AskLog()
        let signIn = GitLabTools.SignIn(token: "t", host: "gitlab.com", projectHost: "gitlab.example.com") { host in
            asked.add(host)
            return host == "gitlab.com" ? "g" : "p"
        }
        #expect(signIn.current() == .token("t"))
        #expect(asked.hosts.isEmpty)
        signIn.refused(.token("t"))
        #expect(signIn.current() == .git("g", host: "gitlab.com"))
        #expect(signIn.current() == .git("g", host: "gitlab.com"))
        #expect(asked.hosts == ["gitlab.com"])
        #expect(signIn.note == nil)
        signIn.refused(.git("g", host: "gitlab.com"))
        #expect(signIn.current() == .git("p", host: "gitlab.example.com"))
        #expect(signIn.current()?.host == "gitlab.example.com")
        #expect(signIn.note?.contains("Set GITLAB_HOST to gitlab.example.com") == true)
        signIn.refused(.git("p", host: "gitlab.example.com"))
        #expect(signIn.current() == nil)
        #expect(asked.hosts == ["gitlab.com", "gitlab.example.com"])
        let reason = signIn.refusal(message: "401 Unauthorized")
        #expect(reason.hasPrefix("gitlab.com didn't accept GITLAB_TOKEN, nor git's sign-in for gitlab.com; gitlab.example.com, where the project's repositories are, didn't accept git's sign-in either (401 Unauthorized)."))
        #expect(reason.contains("https://gitlab.example.com/-/user_settings/personal_access_tokens"))
    }

    /// The project's GitLab is tried only after the host set turned something down: a public project on the host
    /// set is read without signing in.
    @Test func theProjectsGitLabOnlyAfterARefusal() {
        let signIn = GitLabTools.SignIn(token: "", host: "gitlab.com", projectHost: "gitlab.example.com") { $0 == "gitlab.com" ? nil : "p" }
        #expect(signIn.current() == nil)
        signIn.refused(nil)
        #expect(signIn.current() == .git("p", host: "gitlab.example.com"))
    }

    @Test func withoutATokenGitsSignInIsUsed() {
        let signIn = GitLabTools.SignIn(token: "", host: "h") { _ in "g" }
        #expect(signIn.current() == .git("g", host: "h"))
        let none = GitLabTools.SignIn(token: "", host: "h") { _ in nil }
        #expect(none.current() == nil)
        #expect(none.refusal(message: nil).hasPrefix("No GITLAB_TOKEN is set, and git on this Mac has no sign-in for h."))
    }

    @Test func theProjectsHostIsNamedOnlyWhenItIsAnother() {
        #expect(GitLabTools(host: "gitlab.example.com", token: "", allowsWrites: false, projectHost: "GitLab.example.com").projectHost == nil)
        #expect(GitLabTools(host: "gitlab.com", token: "", allowsWrites: false, projectHost: "gitlab.example.com").projectHost == "gitlab.example.com")
    }
}

private final class AskLog: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    var hosts: [String] { lock.withLock { asked } }
    func add(_ host: String) { lock.withLock { asked.append(host) } }
}
