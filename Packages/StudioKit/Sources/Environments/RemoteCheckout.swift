import BuiltinTools
import Foundation
import Store

/// Puts a project's repository on its SSH host. A git URL is cloned there by the host. A folder on this Mac is
/// pushed from here over the same SSH connection, so a private repository needs no token on the host, and the
/// host's copy gets the folder's `origin` as its own. A copy already on the host is left as it is.
public enum RemoteCheckout {
    /// Whether the host answers, and what it is (`uname -sm`), or why it doesn't.
    public static func check(_ host: SSHHost) async throws -> String {
        let result = try await host.run("uname -sm", in: ".", timeout: .seconds(30))
        guard result.status == 0, !result.timedOut else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? String(localized: "\(host.host) doesn’t answer."))
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func prepare(_ repository: ProjectRepository, at path: String, on host: SSHHost, progress: @Sendable (String) -> Void) async throws {
        let remote = shellPath(path)
        let exists = try await host.run("test -e \(remote)/.git && echo yes || (test -e \(remote) && echo other || echo no)", in: ".", timeout: .seconds(30))
        switch exists.output.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "yes":
            return
        case "other":
            throw HostFailure(String(localized: "\(path) on \(host.host) exists and isn’t a git repository. Choose another folder on the host."))
        default:
            break
        }
        switch repository.source {
        case .repository(let url):
            progress(String(localized: "Cloning \(repository.name) on \(host.host)…"))
            try await checked(host.run("mkdir -p \(shellPath((path as NSString).deletingLastPathComponent)) && GIT_TERMINAL_PROMPT=0 git clone -q \(Shell.quote(url)) \(remote)", in: ".", timeout: .seconds(1800)))
        case .folder(let local):
            progress(String(localized: "Copying \(repository.name) to \(host.host)…"))
            let branch = try await git(["rev-parse", "--abbrev-ref", "HEAD"], in: local)
            let origin = try? await git(["remote", "get-url", "origin"], in: local)
            try await checked(host.run(
                "mkdir -p \(remote) && cd \(remote) && git init -q && git config receive.denyCurrentBranch updateInstead",
                in: ".", timeout: .seconds(60)
            ))
            _ = try await git(["push", "-q", pushAddress(host: host.host, path: path), "HEAD:refs/heads/\(branch)"], in: local, ssh: host, timeout: .seconds(1800))
            var finish = "cd \(remote) && git checkout -q -f \(Shell.quote(branch))"
            if let origin, !origin.isEmpty { finish += " && git remote add origin \(Shell.quote(origin))" }
            try await checked(host.run(finish, in: ".", timeout: .seconds(120)))
        }
    }

    /// A path for the host's shell: `~` stays the home folder, the rest is quoted.
    static func shellPath(_ path: String) -> String {
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") { return "\"$HOME\"/" + Shell.quote(String(path.dropFirst(2))) }
        return Shell.quote(path)
    }

    /// Where `git push` sends to: scp-style, so a `~/` path is relative to the home folder.
    static func pushAddress(host: String, path: String) -> String {
        // The user and port come with `ssh`'s options in GIT_SSH_COMMAND; scp-style addresses can't carry a port.
        "\(host):" + (path.hasPrefix("~/") ? String(path.dropFirst(2)) : path)
    }

    private static func checked(_ output: CommandOutput) throws {
        guard output.status == 0, !output.timedOut else {
            throw HostFailure(output.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Runs this Mac's git in `folder`; with `ssh`, git reaches the host through that host's options.
    private static func git(_ arguments: [String], in folder: String, ssh: SSHHost? = nil, timeout: Duration = .seconds(60)) async throws -> String {
        var environment = ["PATH": ProcessRunner.toolPath, "GIT_TERMINAL_PROMPT": "0"]
        if let ssh {
            environment.merge(ssh.environment) { _, new in new }
            environment["GIT_SSH_COMMAND"] = (["ssh"] + ssh.options).map { $0.contains(" ") ? Shell.quote($0) : $0 }.joined(separator: " ")
        }
        let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: URL(filePath: folder, directoryHint: .isDirectory), environment: environment, timeout: timeout)
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
