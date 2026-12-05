import CryptoKit
import Foundation

/// AI Studio's sbx kits (`kits/` in the repository): mixins that put a language's toolchain and debugger into a
/// project's sandbox, so its programs run and debug there. Picked by the files the project has, written to
/// Application Support and passed to `sbx create --kit`, where sbx builds them once in its builder sandbox.
public enum SandboxKits {
    public struct Kit: Sendable, Equatable {
        public let name: String
        public let title: String
        /// Kits it needs beside it: Rust links and debugs with the native kit.
        public let needs: [String]
    }

    public static let all: [Kit] = [
        Kit(name: "go", title: "Go and Delve", needs: []),
        Kit(name: "python", title: "Python debugging", needs: []),
        Kit(name: "node", title: "Node and js-debug", needs: []),
        Kit(name: "dotnet", title: ".NET and netcoredbg", needs: []),
        Kit(name: "native", title: "C, C++, GDB and LLDB", needs: []),
        Kit(name: "rust", title: "Rust", needs: ["native"]),
        Kit(name: "flutter", title: "Flutter and Dart", needs: []),
        // A browser for debugging Flutter web apps there; the app's page is shown on the Mac.
        Kit(name: "chromium", title: "Chromium", needs: []),
        Kit(name: "java", title: "Java, Maven, Gradle and JDT LS", needs: []),
        Kit(name: "kotlin", title: "Kotlin language server", needs: ["java"]),
        Kit(name: "swift", title: "Swift, SourceKit-LSP and LLDB", needs: []),
    ]

    /// The kits a project needs by the files in its repositories, four folders deep as run configurations are
    /// looked for (a monorepo's `apps/backend/iam/go.mod`), in `all`'s order.
    public static func needed(in folders: [URL]) -> [Kit] {
        var names = Set<String>()
        let manager = FileManager.default
        func look(_ folder: URL, depth: Int) {
            guard let entries = try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else { return }
            // A Flutter app for the web.
            if entries.contains("pubspec.yaml"), entries.contains("web") { names.insert("chromium") }
            for entry in entries where !entry.hasPrefix(".") && !["node_modules", "vendor", "target", "bin", "obj", "build", "Pods", "DerivedData"].contains(entry) {
                let lower = entry.lowercased()
                let ext = (lower as NSString).pathExtension
                switch true {
                case lower == "go.mod", ext == "go": names.insert("go")
                case lower == "pyproject.toml", lower == "requirements.txt", lower == "setup.py", lower == "pipfile", ext == "py": names.insert("python")
                case lower == "package.json", lower == "tsconfig.json", ["js", "mjs", "ts", "mts"].contains(ext): names.insert("node")
                case ["csproj", "fsproj", "sln", "slnx", "cs"].contains(ext): names.insert("dotnet")
                case lower == "cargo.toml", ext == "rs": names.insert("rust")
                case lower == "pubspec.yaml", ext == "dart": names.insert("flutter")
                case lower == "pom.xml", lower == "build.gradle", lower == "build.gradle.kts", ext == "java": names.insert("java")
                case ext == "kt": names.insert("kotlin")
                // A package, not any .swift file: an app for Apple's platforms builds on the Mac, not in Linux.
                case lower == "package.swift": names.insert("swift")
                case lower == "cmakelists.txt", ["c", "cc", "cpp", "cxx", "h", "hpp"].contains(ext): names.insert("native")
                default: break
                }
                var isFolder: ObjCBool = false
                let path = folder.appending(path: entry)
                if depth > 0, manager.fileExists(atPath: path.path(percentEncoded: false), isDirectory: &isFolder), isFolder.boolValue {
                    look(path, depth: depth - 1)
                }
            }
        }
        for folder in folders { look(folder, depth: 4) }
        for kit in all where names.contains(kit.name) { names.formUnion(kit.needs) }
        return all.filter { names.contains($0.name) }
    }

    // MARK: Published kits

    /// Where the kits are published, built for arm64 and amd64 (`scripts/publish-kits.sh`, run on a Mac).
    public static let registry = "docker.io/rtm00"

    /// The tag a kit is published under: SHA-256 over its files as AI Studio carries them, as
    /// `scripts/kit-tag.py` computes it for publishing — so a changed kit is a new tag.
    public static func tag(_ kit: Kit) -> String {
        var hash = SHA256()
        for (name, text) in (files[kit.name] ?? [:]).sorted(by: { $0.key < $1.key }) {
            hash.update(data: Data(name.utf8) + Data([0]) + Data(text.utf8) + Data([0]))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    /// The published kit: `docker.io/rtm00/ai-studio-go:<tag>`.
    public static func reference(_ kit: Kit) -> String {
        "\(registry)/ai-studio-\(kit.name):\(tag(kit))"
    }

    /// Whether Docker Hub has this very kit; false when it can't be asked.
    public static func isPublished(_ kit: Kit, session: URLSession = .shared) async -> Bool {
        let namespace = registry.split(separator: "/").last.map(String.init) ?? ""
        guard let url = URL(string: "https://hub.docker.com/v2/namespaces/\(namespace)/repositories/ai-studio-\(kit.name)/tags/\(tag(kit))") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// What `sbx create --kit` gets for each kit: the published one where Docker Hub has it, so the sandbox
    /// downloads it built; otherwise its files, which sbx builds in its builder.
    public static func sources(for kits: [Kit], published: @Sendable (Kit) async -> Bool = { await isPublished($0) }) async throws -> [String] {
        var sources: [String] = []
        for kit in kits {
            if await published(kit) {
                sources.append(reference(kit))
            } else {
                sources += try install([kit]).map { $0.path(percentEncoded: false) }
            }
        }
        return sources
    }

    /// `~/Library/Application Support/AI Studio/kits`.
    public static var folder: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/kits", directoryHint: .isDirectory) }

    /// Writes the kits' files where sbx reads them, replacing older copies; returns each kit's folder.
    @discardableResult
    public static func install(_ kits: [Kit], into root: URL = folder) throws -> [URL] {
        try kits.map { kit in
            let target = root.appending(path: kit.name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for (name, text) in files[kit.name] ?? [:] {
                let file = target.appending(path: name)
                if (try? String(contentsOf: file, encoding: .utf8)) != text { try text.write(to: file, atomically: true, encoding: .utf8) }
            }
            return target
        }
    }
}
