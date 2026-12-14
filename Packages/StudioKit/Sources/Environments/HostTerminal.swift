import BuiltinTools
import Foundation

/// How to start an interactive shell on a host, for a terminal inside AI Studio: the user's own login shell on this
/// Mac (zsh unless they chose another), theirs on an SSH host through `ssh -t`, and bash in a sandbox through
/// `sbx exec -it`. Each gets a real pseudo-terminal, so full-screen programs work.
public enum HostTerminal {
    /// The shell for `host`, started in `folder`; nil for a host it doesn't know.
    public static func shell(on host: any ProjectHost, in folder: String?) -> ProcessLaunch? {
        switch host {
        case is LocalHost: local(in: folder)
        case let remote as SSHHost: ssh(remote, in: folder)
        case let sandbox as SandboxHost: self.sandbox(sandbox.name, in: folder)
        case let container as ContainerHost: self.container(container.name, in: folder)
        default: nil
        }
    }

    /// The shell chosen in Settings → Editor → Terminal for new terminals on this Mac; empty is the account's own.
    public static let shellKey = "TerminalShell"

    /// The shell new terminals on this Mac start: the one chosen in Settings, if it is still there, else the account's.
    public static var preferredShell: String {
        let chosen = UserDefaults.standard.string(forKey: shellKey) ?? ""
        return !chosen.isEmpty && FileManager.default.isExecutableFile(atPath: chosen) ? chosen : loginShell
    }

    /// A login shell on this Mac: the one chosen in Settings unless another is named.
    public static func local(in folder: String?, shell: String? = nil) -> ProcessLaunch {
        let shell = shell ?? preferredShell
        return ProcessLaunch(executable: shell, arguments: ["-l"], environment: ["SHELL": shell], directory: folder ?? NSHomeDirectory())
    }

    /// The shells this Mac offers (`/etc/shells` and Homebrew's), the chosen one first, one of each name.
    public static var localShells: [String] {
        let listed = (try? String(contentsOfFile: "/etc/shells", encoding: .utf8))?.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("/") } ?? []
        let brew = ["fish", "nu", "bash", "zsh"].flatMap { ["/opt/homebrew/bin/\($0)", "/usr/local/bin/\($0)"] }
        var seen = Set<String>()
        return ([preferredShell, loginShell] + listed + brew).filter { path in
            let name = (path as NSString).lastPathComponent
            guard ["zsh", "bash", "fish", "nu"].contains(name), FileManager.default.isExecutableFile(atPath: path) else { return false }
            return seen.insert(name).inserted
        }
    }

    /// A shell on an SSH host, through the shared connection; the folder if it is there, else the home folder.
    public static func ssh(_ host: SSHHost, in folder: String?) -> ProcessLaunch {
        let start = folder.map { "cd \(Shell.quote($0)) 2>/dev/null; " } ?? ""
        return ProcessLaunch(executable: "/usr/bin/ssh", arguments: host.options + ["-t", host.host, "--", start + "exec \"${SHELL:-/bin/sh}\" -l"],
                             environment: host.environment)
    }

    /// bash in a sandbox, which sbx starts if it is stopped; in the folder if the sandbox has it.
    public static func sandbox(_ name: String, in folder: String? = nil) -> ProcessLaunch {
        let shell = folder.map { ["sh", "-c", "cd \(Shell.quote($0)) 2>/dev/null; exec bash -l"] } ?? ["bash", "-l"]
        return ProcessLaunch(executable: DockerSandboxes.executable ?? "sbx", arguments: ["exec", "-it", name] + shell,
                             environment: ["PATH": DockerSandboxes.pathWithoutDocker])
    }

    /// bash in an Apple container, in the folder if it has it. It must be running: the terminal starts it first.
    public static func container(_ name: String, in folder: String? = nil) -> ProcessLaunch {
        let start = folder.map { "cd \(Shell.quote($0)) 2>/dev/null; " } ?? ""
        let executable = AppleContainers.executable ?? "container"
        let script = "\(Shell.quote(executable)) start \(Shell.quote(name)) >/dev/null 2>&1; exec \(Shell.quote(executable)) exec --interactive --tty \(Shell.quote(name)) sh -c \(Shell.quote(start + "exec bash -l"))"
        return ProcessLaunch(executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": ProcessRunner.toolPath])
    }

    /// The shell the user's account has, as Terminal starts it.
    public static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell, let path = String(validatingCString: shell),
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return "/bin/zsh"
    }
}
