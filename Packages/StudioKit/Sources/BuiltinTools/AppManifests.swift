import Foundation

enum AppManifests {
    private static let limit = 1_048_576

    static func read(_ root: URL) -> [String] {
        let contents = root.appending(path: "Contents")
        var rows = [String]()
        for path in ["Resources/app.asar", "Resources/app/package.json", "Resources/package.json"] {
            guard let file = open(contents.appending(path: path)) else { continue }
            defer { try? file.close() }
            let data = path.hasSuffix(".asar") ? try? package(file) : try? file.read(upToCount: limit + 1)
            guard let data, data.count <= limit, let manifest = try? JSONDecoder().decode(Package.self, from: data) else { continue }
            rows.append(path)
            if let name = manifest.name { rows.append(name + (manifest.version.map { "@" + $0 } ?? "")) }
            if let main = manifest.main { rows.append("main = " + main) }
            let declared = (manifest.dependencies ?? [:]).sorted(by: { $0.key < $1.key }).map { $0.key + " " + $0.value }
                + (manifest.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }).map { $0.key + " " + $0.value + " (optional)" }
            rows += declared.prefix(200)
            if declared.count > 200 { rows.append("…") }
            break
        }
        for folder in ["MacOS", "Resources", "MonoBundle"] {
            let directory = contents.appending(path: folder)
            guard directory.resolvingSymlinksInPath().path == directory.path,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { continue }
            for name in names.filter({ $0.hasSuffix(".runtimeconfig.json") }).sorted().prefix(32) {
                guard let file = open(directory.appending(path: name)) else { continue }
                defer { try? file.close() }
                guard let data = try? file.read(upToCount: limit + 1), data.count <= limit,
                      let config = try? JSONDecoder().decode(Config.self, from: data) else { continue }
                let options = config.runtimeOptions
                rows.append(folder + "/" + name)
                if let target = options.tfm { rows.append(".NET · " + target) }
                let single = options.framework.map { [$0] } ?? []
                for item in single + (options.frameworks ?? []) + (options.includedFrameworks ?? []) {
                    rows.append(item.name + " " + item.version)
                }
            }
        }
        return rows
    }

    private static func open(_ url: URL) -> FileHandle? {
        guard url.resolvingSymlinksInPath().path == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return try? FileHandle(forReadingFrom: url)
    }

    private struct Package: Decodable {
        let name, version, main: String?
        let dependencies, optionalDependencies: [String: String]?
    }

    private struct Config: Decodable {
        struct Framework: Decodable { let name, version: String }
        struct Options: Decodable {
            let tfm: String?
            let framework: Framework?
            let frameworks, includedFrameworks: [Framework]?
        }
        let runtimeOptions: Options
    }

    private struct Header: Decodable {
        struct Entry: Decodable { let size: Int; let offset: String; let unpacked: Bool? }
        struct Files: Decodable {
            let package: Entry
            enum CodingKeys: String, CodingKey { case package = "package.json" }
        }
        let files: Files
    }

    // ASAR stores two little-endian pickles before the file payloads.
    private static func package(_ file: FileHandle) throws -> Data? {
        guard let prefix = try file.read(upToCount: 16), prefix.count == 16 else { return nil }
        func word(_ index: Int) -> Int {
            prefix.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt32.self))) }
        }
        let length = word(4), count = word(12)
        guard word(0) == 4, length == word(8) + 4, length >= count + 8, length <= 16 * limit,
              let data = try file.read(upToCount: count), data.count == count else { return nil }
        let entry = try JSONDecoder().decode(Header.self, from: data).files.package
        guard entry.unpacked != true, (1...limit).contains(entry.size),
              let offset = UInt64(entry.offset) else { return nil }
        let end = try file.seekToEnd()
        let start = UInt64(8 + length)
        guard end >= start, offset <= end - start, UInt64(entry.size) <= end - start - offset else { return nil }
        try file.seek(toOffset: start + offset)
        return try file.read(upToCount: entry.size)
    }
}
