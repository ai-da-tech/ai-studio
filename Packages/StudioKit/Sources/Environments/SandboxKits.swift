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
        Kit(name: "java", title: "Java, Maven, Gradle and JDT LS", needs: []),
        Kit(name: "kotlin", title: "Kotlin language server", needs: ["java"]),
        Kit(name: "swift", title: "Swift, SourceKit-LSP and LLDB", needs: []),
    ]

    /// The kits a project needs by the files in its repositories, two folders deep, in `all`'s order.
    public static func needed(in folders: [URL]) -> [Kit] {
        var names = Set<String>()
        let manager = FileManager.default
        func look(_ folder: URL, depth: Int) {
            guard let entries = try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else { return }
            for entry in entries where !entry.hasPrefix(".") && !["node_modules", "vendor", "target", "bin", "obj", "build"].contains(entry) {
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
        for folder in folders { look(folder, depth: 2) }
        for kit in all where names.contains(kit.name) { names.formUnion(kit.needs) }
        return all.filter { names.contains($0.name) }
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
