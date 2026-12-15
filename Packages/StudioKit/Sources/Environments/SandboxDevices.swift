import Foundation

/// The devices a project's compose files hand to their containers that a Docker Sandbox's `/dev` lacks: its
/// kernel has TUN and FUSE, their nodes aren't made — a VPN's container (`devices: [/dev/net/tun]`) fails to start
/// with “error gathering device information”, and every service waiting on it with it (t.project's admin,
/// 2026-12-15). `/dev` is made anew when the sandbox starts, so they are made before each run.
public enum SandboxDevices {
    /// The device nodes AI Studio makes, with their numbers.
    static let known: [(path: String, major: Int, minor: Int)] = [("/dev/net/tun", 10, 200), ("/dev/fuse", 10, 229)]

    /// The known devices a compose file names.
    public static func named(in text: String) -> [String] {
        known.map(\.path).filter { path in
            text.split(separator: "\n").contains { line in
                let code = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                return code.contains(path)
            }
        }
    }

    public static func needed(in folders: [String], on host: any ProjectHost) async -> [String] {
        let roots = folders.map(Shell.quote).joined(separator: " ")
        guard !roots.isEmpty else { return [] }
        let find = "find \(roots) \\( -name node_modules -o -name .git -o -name build -o -name .dart_tool \\) -prune -o -type f \\( "
            + "-name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' -o -name 'compose*.yml' -o -name 'compose*.yaml' \\) -print 2>/dev/null | head -100"
        guard let listed = try? await host.run(find, in: folders[0], timeout: .seconds(30)) else { return [] }
        var devices: [String] = []
        for path in listed.output.split(separator: "\n").map(String.init) where !path.isEmpty {
            guard let data = try? await host.read(path) else { continue }
            for device in named(in: String(decoding: data, as: UTF8.self)) where !devices.contains(device) { devices.append(device) }
        }
        return devices
    }

    /// The script that makes the devices that are missing.
    static func script(for devices: [String]) -> String {
        known.filter { devices.contains($0.path) }.map { device in
            let folder = (device.path as NSString).deletingLastPathComponent
            return "[ -e \(device.path) ] || { sudo mkdir -p \(folder) && sudo mknod -m 666 \(device.path) c \(device.major) \(device.minor); }"
        }.joined(separator: " && ")
    }

    /// Before a run that uses docker in `sandbox`: makes the devices its compose files hand to containers; returns
    /// those that couldn't be made.
    public static func ensure(in sandbox: String, folders: [String]) async -> [String] {
        let host = SandboxHost(name: sandbox)
        let devices = await needed(in: folders, on: host)
        guard !devices.isEmpty else { return [] }
        let result = try? await host.run(script(for: devices), in: "/", timeout: .seconds(60))
        return result?.status == 0 ? [] : devices
    }
}
