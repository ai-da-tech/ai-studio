import Foundation

/// Images of another processor in a Docker Sandbox: a compose service or a Dockerfile pinned to `linux/amd64` —
/// an image published for Intel alone, such as deepface's — fails there with `exec format error`, as the sandbox's
/// Linux on Apple silicon runs arm64 only. Before a run that uses Docker there, AI Studio gives the sandbox's
/// kernel QEMU's emulation of the platforms the project names: binfmt_misc mounted (sbx's image has no `mount`, so
/// through python3 as root) and tonistiigi/binfmt's handlers installed — again after each start, as a stopped
/// sandbox's kernel forgets them.
public enum ForeignPlatforms {
    /// The platforms other than arm64 a compose file or Dockerfile names: `amd64`, `386`, `riscv64`…
    public static func named(in text: String) -> [String] {
        var found: [String] = []
        for match in text.matches(of: /(?i)(?:platform:\s*["']?|--platform[=\s]+["']?)linux\/([a-z0-9_]+)/) {
            var arch = String(match.1).lowercased()
            if arch == "x86_64" { arch = "amd64" }
            guard !["arm64", "aarch64", "arm64v8"].contains(arch), !found.contains(arch) else { continue }
            found.append(arch)
        }
        return found
    }

    /// The platforms the project's compose files and Dockerfiles name, as `host` sees its folders.
    public static func needed(in folders: [String], on host: any ProjectHost) async -> [String] {
        let roots = folders.map(Shell.quote).joined(separator: " ")
        guard !roots.isEmpty else { return [] }
        let find = "find \(roots) \\( -name node_modules -o -name .git -o -name build -o -name .dart_tool \\) -prune -o -type f \\( "
            + "-name 'Dockerfile' -o -name 'Dockerfile.*' -o -name '*.Dockerfile' -o -name '*.dockerfile' -o -name 'docker-compose*.yml' "
            + "-o -name 'docker-compose*.yaml' -o -name 'compose*.yml' -o -name 'compose*.yaml' \\) -print 2>/dev/null | head -200"
        guard let listed = try? await host.run(find, in: folders[0], timeout: .seconds(30)) else { return [] }
        var platforms: [String] = []
        for path in listed.output.split(separator: "\n").map(String.init) where !path.isEmpty {
            guard let data = try? await host.read(path) else { continue }
            for arch in named(in: String(decoding: data, as: UTF8.self)) where !platforms.contains(arch) { platforms.append(arch) }
        }
        return platforms
    }

    /// The script that gives the sandbox's kernel the platforms' emulation, doing nothing where it has it already.
    static func script(for platforms: [String]) -> String {
        let handlers = platforms.map { "qemu-\(qemuName($0))" }
        let present = handlers.map { "[ -e \"$f/\($0)\" ]" }.joined(separator: " && ")
        let mount = #"import ctypes,os,sys; l=ctypes.CDLL(None,use_errno=True); sys.exit(0 if l.mount(b"binfmt_misc",b"/proc/sys/fs/binfmt_misc",b"binfmt_misc",0,None)==0 else 1)"#
        return [
            "f=/proc/sys/fs/binfmt_misc",
            "if \(present); then exit 0; fi",
            "[ -e \"$f/register\" ] || sudo -n mount -t binfmt_misc binfmt_misc \"$f\" 2>/dev/null || sudo -n python3 -c \(Shell.quote(mount))",
            "docker run --privileged --rm tonistiigi/binfmt --install \(platforms.joined(separator: ",")) >/dev/null",
            present,
        ].joined(separator: "\n")
    }

    /// QEMU's name of a platform's processor.
    static func qemuName(_ arch: String) -> String {
        switch arch {
        case "amd64": "x86_64"
        case "386": "i386"
        case "arm", "armv7", "armv6": "arm"
        case "ppc64le": "ppc64le"
        default: arch
        }
    }

    /// What `prepare` made of the project's platforms.
    public struct Preparation: Sendable, Equatable {
        /// The platforms emulated now; empty when the project names none.
        public let platforms: [String]
        /// Whether the emulation couldn't be installed.
        public let failed: Bool
        /// The kernel's page size: above 4 KB — sbx's kernel has 16 KB — QEMU can't map the segments of an Intel
        /// library built for 4 KB pages, so a program with native libraries (numpy, TensorFlow) fails with
        /// "failed to map segment from shared object" (t.project's deepface, 2026-12-15).
        public let pageSize: Int
        public var pagesTooLarge: Bool { !platforms.isEmpty && pageSize > 4096 }
    }

    /// Before a run that uses Docker in `sandbox`: the emulation of the platforms the project names, when it lacks
    /// it.
    public static func prepare(in sandbox: String, folders: [String]) async -> Preparation {
        let host = SandboxHost(name: sandbox)
        let platforms = await needed(in: folders, on: host)
        guard !platforms.isEmpty else { return Preparation(platforms: [], failed: false, pageSize: 0) }
        let page = (try? await host.run("getconf PAGESIZE", in: "/", timeout: .seconds(20))).flatMap { Int($0.output.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        guard let result = try? await host.run(script(for: platforms), in: "/", timeout: .seconds(300)), result.status == 0 else {
            return Preparation(platforms: platforms, failed: true, pageSize: page)
        }
        return Preparation(platforms: platforms, failed: false, pageSize: page)
    }

    /// Whether a run's script runs Docker: compose, `docker run`, a build.
    public static func usesDocker(_ script: String) -> Bool {
        script.range(of: #"\bdocker(-compose)?\s"#, options: .regularExpression) != nil
    }
}
