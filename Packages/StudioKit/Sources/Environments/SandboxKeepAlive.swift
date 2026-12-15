import Foundation
import Synchronization

/// Keeps a Docker Sandbox running while AI Studio is open. sbx stops a sandbox 30 seconds after its last session
/// ends — every `sbx exec` is one — and with it what a run left behind: the services a project's
/// `docker compose up -d` started died before the debugger attached, and a sandbox started with AI Studio stood
/// stopped half a minute later (t.project, 2026-12-15). A session that only waits is held for each sandbox
/// AI Studio starts or a project opens; it ends when the sandbox is stopped, and when AI Studio quits.
public final class SandboxKeepAlive: Sendable {
    public static let shared = SandboxKeepAlive()

    private let held = Mutex<[String: Process]>([:])

    /// The sandboxes held now.
    public var names: [String] { held.withLock { $0.keys.sorted() } }

    /// Holds a session in `sandbox`, unless one is held already; starts it if it is stopped.
    public func hold(_ sandbox: String) {
        guard let executable = DockerSandboxes.executable else { return }
        held.withLock { held in
            if let process = held[sandbox], process.isRunning { return }
            let process = Process()
            process.executableURL = URL(filePath: executable)
            process.arguments = Self.arguments(sandbox)
            process.environment = ["PATH": DockerSandboxes.pathWithoutDocker, "HOME": NSHomeDirectory()]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            // Stopped by the user or removed: the session ends with it, and is forgotten.
            process.terminationHandler = { [weak self] ended in
                self?.held.withLock { held in
                    if held[sandbox] === ended { held.removeValue(forKey: sandbox) }
                }
            }
            do {
                try process.run()
                held[sandbox] = process
            } catch {}
        }
    }

    /// Lets the sandbox stop by itself, as sbx does, half a minute after its last other session.
    public func release(_ sandbox: String) {
        held.withLock { $0.removeValue(forKey: sandbox) }?.terminate()
    }

    public func releaseAll() {
        for process in held.withLock({ held in defer { held.removeAll() }; return Array(held.values) }) { process.terminate() }
    }

    /// The session: a command that only waits, in the sandbox.
    static func arguments(_ sandbox: String) -> [String] {
        ["--no-input", "exec", sandbox, "sleep", "infinity"]
    }
}
