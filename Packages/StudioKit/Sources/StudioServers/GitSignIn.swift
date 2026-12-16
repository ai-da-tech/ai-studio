import Foundation

/// What git on this Mac already knows of a code host: where the project's repositories live, and how git signs in
/// there. A GitLab server set to the wrong host, or with a token GitLab turned down, still works when git does —
/// the user commits and pushes, so AI Studio should reach GitLab too (the user, 2026-12-16).
enum GitSignIn {
    /// The hosts of the remotes of the repositories in `folder` and the folders under it, most used first, read
    /// from each `.git/config` without running git.
    static func remoteHosts(around folder: URL, depth: Int = 3) -> [String] {
        // Not a project's folder — started from / or the home folder — isn't searched: that would read all the
        // disk, and folders macOS asks the user about (Documents, Desktop).
        let path = folder.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
        if path.isEmpty || home == path || home.hasPrefix(path + "/") { return [] }
        var counts: [String: Int] = [:]
        var order: [String] = []
        func visit(_ url: URL, _ level: Int) {
            let config = url.appending(path: ".git/config")
            if let text = try? String(contentsOf: config, encoding: .utf8) {
                for host in hosts(inGitConfig: text) {
                    if counts[host] == nil { order.append(host) }
                    counts[host, default: 0] += 1
                }
            }
            guard level < depth,
                  let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            else { return }
            for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if skipped.contains(child.lastPathComponent) { continue }
                visit(child, level + 1)
            }
        }
        visit(folder, 0)
        return order.enumerated().sorted { (counts[$0.element]!, -$0.offset) > (counts[$1.element]!, -$1.offset) }.map(\.element)
    }

    private static let skipped: Set<String> = ["node_modules", "build", "Build", "DerivedData", "Pods", "vendor", "target", "dist"]

    /// The hosts of `url = …` lines in a git config: `https://[user@]host[:port]/…`, `ssh://git@host[:port]/…` and
    /// `git@host:path`.
    static func hosts(inGitConfig text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "url" else { return nil }
            return host(ofRemote: parts[1].trimmingCharacters(in: .whitespaces))
        }
    }

    static func host(ofRemote remote: String) -> String? {
        if remote.contains("://") {
            return URLComponents(string: remote)?.host?.lowercased()
        }
        // scp-like: [user@]host:path
        guard let colon = remote.firstIndex(of: ":"), !remote.hasPrefix("/") else { return nil }
        let before = remote[..<colon]
        let host = before.split(separator: "@").last.map(String.init) ?? String(before)
        return host.isEmpty ? nil : host.lowercased()
    }

    /// Hosts that aren't GitLab.
    static let notGitLab: Set<String> = ["github.com", "bitbucket.org", "dev.azure.com", "ssh.dev.azure.com", "vs-ssh.visualstudio.com"]

    /// The GitLab the project's repositories are on: the most used remote host that isn't another forge.
    static func gitLabHost(around folder: URL) -> String? {
        remoteHosts(around: folder).first { !notGitLab.contains($0) }
    }

    /// The password or token git keeps for `https://host`, asked of git's own credential helpers (the keychain,
    /// Git Credential Manager), which never ask the user here: nil when git has none.
    static func password(for host: String, in folder: URL?) -> String? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["git", "credential", "fill"]
        if let folder { process.currentDirectoryURL = folder }
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GCM_INTERACTIVE"] = "never"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["SSH_ASKPASS"] = "/usr/bin/false"
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        input.fileHandleForWriting.write(Data("protocol=https\nhost=\(host)\n\n".utf8))
        try? input.fileHandleForWriting.close()
        // A helper that would ask anyway is stopped after a while: no sign-in then.
        let pid = process.processIdentifier
        let timer = DispatchWorkItem { if process.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return password(inCredential: String(decoding: data, as: UTF8.self))
    }

    static func password(inCredential text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("password=") {
            let value = String(line.dropFirst("password=".count))
            return value.isEmpty ? nil : value
        }
        return nil
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        var text = self
        while text.hasSuffix(suffix) { text.removeLast(suffix.count) }
        return text
    }
}
