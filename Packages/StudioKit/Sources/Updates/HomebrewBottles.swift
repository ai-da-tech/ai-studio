import CryptoKit
import Foundation

/// Homebrew's built packages (bottles) poured into AI Studio's own folder, without Homebrew: a formula and the
/// formulae it needs, as formulae.brew.sh describes them, each downloaded from Homebrew's registry, checked against
/// the SHA-256 the formula gives, unpacked into `Cellar/<name>/<version>` with `opt/<name>` pointing at it, the
/// `@@HOMEBREW_PREFIX@@` and `@@HOMEBREW_CELLAR@@` places in its programs and libraries rewritten to this folder,
/// and each signed again for this Mac. The database clients (libpq, mysql-client) come this way.
public struct HomebrewBottles: Sendable {
    /// `~/Library/Application Support/AI Studio/tools/brew` unless given.
    public let prefix: URL

    public init(prefix: URL = URL.applicationSupportDirectory.appending(path: "AI Studio/tools/brew")) {
        self.prefix = prefix
    }

    public var cellar: URL { prefix.appending(path: "Cellar") }

    /// A formula's `opt` folder: its installed version, whatever it is.
    public func opt(_ name: String) -> URL { prefix.appending(path: "opt/\(name)") }

    public func isInstalled(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: opt(name).appending(path: ".ai-studio-poured").path(percentEncoded: false))
    }

    /// One formula's bottle for this Mac.
    public struct Bottle: Sendable, Equatable {
        public let name: String
        /// With Homebrew's revision (`1.2.3_1`), as its Cellar folder is named.
        public let version: String
        public let dependencies: [String]
        public let url: URL
        public let sha256: String
    }

    /// The bottle tags this Mac takes, newest first: its own macOS's, then older ones, then `all`.
    public static func tags(major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> [String] {
        let names = [(27, "golden_gate"), (26, "tahoe"), (15, "sequoia"), (14, "sonoma"), (13, "ventura")]
        return names.filter { $0.0 <= major }.map { "arm64_\($0.1)" } + ["all"]
    }

    /// The bottle in formulae.brew.sh's description of a formula.
    public static func bottle(in json: Any, tags: [String] = tags()) -> Bottle? {
        guard let formula = json as? [String: Any], let name = formula["name"] as? String,
              let version = (formula["versions"] as? [String: Any])?["stable"] as? String,
              let files = ((formula["bottle"] as? [String: Any])?["stable"] as? [String: Any])?["files"] as? [String: Any],
              let file = tags.lazy.compactMap({ files[$0] as? [String: Any] }).first,
              let url = (file["url"] as? String).flatMap(URL.init(string:)),
              let sha = (file["sha256"] as? String)?.lowercased(), sha.count == 64 else { return nil }
        let revision = formula["revision"] as? Int ?? 0
        return Bottle(name: name, version: revision > 0 ? "\(version)_\(revision)" : version,
                      dependencies: formula["dependencies"] as? [String] ?? [], url: url, sha256: sha)
    }

    public func bottle(_ name: String, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> Bottle {
        var request = URLRequest(url: URL(string: "https://formulae.brew.sh/api/formula/\(name).json")!)
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard response.statusCode == 200 else { throw UpdateError("formulae.brew.sh answered \(response.statusCode) for \(name).") }
        guard let bottle = Self.bottle(in: try JSONSerialization.jsonObject(with: data)) else {
            throw UpdateError("Homebrew has no build of \(name) for this Mac.")
        }
        return bottle
    }

    /// The formula and every formula it needs, those it needs first.
    public func closure(of name: String, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> [Bottle] {
        var ordered: [Bottle] = []
        var seen: Set<String> = []
        func visit(_ name: String) async throws {
            guard seen.insert(name).inserted else { return }
            let bottle = try await bottle(name, transport: transport)
            for dependency in bottle.dependencies { try await visit(dependency) }
            ordered.append(bottle)
        }
        try await visit(name)
        return ordered
    }

    /// Downloads from Homebrew's registry: its anonymous token goes to ghcr.io only, not on to the storage it
    /// redirects to, which never answers a request that carries it.
    public static let registryTransport: UpdateTransport = { request in
        let (data, response) = try await URLSession.shared.data(for: request, delegate: RegistryRedirects())
        guard let http = response as? HTTPURLResponse else { throw UpdateError("Homebrew’s registry sent no HTTP answer.") }
        return (data, http)
    }

    /// Pours the formula and the formulae its programs and libraries load, skipping what is poured already at the
    /// same version. Only what is loaded comes: a formula's other dependencies (ICU for PostgreSQL's server, say)
    /// aren't needed by its clients. `progress` hears each formula's name as it starts.
    public func install(_ name: String, transport: @escaping UpdateTransport = registryTransport,
                        progress: @Sendable (String) -> Void = { _ in }) async throws {
        var queue = [name]
        var seen: Set<String> = []
        while let next = queue.popLast() {
            guard seen.insert(next).inserted else { continue }
            let bottle = try await bottle(next, transport: transport)
            let keg = cellar.appending(path: "\(bottle.name)/\(bottle.version)")
            let marker = keg.appending(path: ".ai-studio-poured")
            if isInstalled(bottle.name), (try? FileManager.default.destinationOfSymbolicLink(atPath: opt(bottle.name).path(percentEncoded: false))) == keg.path(percentEncoded: false) {
                queue += Self.loaded(in: marker)
                continue
            }
            progress(bottle.name)
            queue += try await pour(bottle, transport: transport)
        }
    }

    /// The formulae a poured keg loads, as its marker lists them.
    static func loaded(in marker: URL) -> [String] {
        ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Removes every poured formula.
    public func uninstall() throws {
        try FileManager.default.removeItem(at: prefix)
    }

    /// Pours one bottle; gives the formulae its files load.
    func pour(_ bottle: Bottle, transport: @escaping UpdateTransport) async throws -> [String] {
        var request = URLRequest(url: bottle.url)
        // Homebrew's registry gives its public packages to an anonymous token.
        request.setValue("Bearer QQ==", forHTTPHeaderField: "Authorization")
        let (archive, response) = try await transport(request)
        guard response.statusCode == 200 else { throw UpdateError("\(response.statusCode) downloading \(bottle.name).") }
        let actual = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard actual == bottle.sha256 else { throw UpdateError("The \(bottle.name) download doesn’t match its SHA-256; nothing was installed.") }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: cellar, withIntermediateDirectories: true)
        let work = prefix.appending(path: ".part-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: work) }
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        let file = work.appending(path: "bottle.tar.gz")
        try archive.write(to: file)
        try await Self.run("/usr/bin/tar", ["-xzf", file.path(percentEncoded: false), "-C", work.path(percentEncoded: false)])
        let unpacked = work.appending(path: "\(bottle.name)/\(bottle.version)")
        guard fileManager.fileExists(atPath: unpacked.path(percentEncoded: false)) else {
            throw UpdateError("The \(bottle.name) package has no \(bottle.name)/\(bottle.version) in it.")
        }
        let loaded = try await relocate(unpacked).subtracting([bottle.name]).sorted()

        let keg = cellar.appending(path: "\(bottle.name)/\(bottle.version)")
        try? fileManager.removeItem(at: cellar.appending(path: bottle.name))
        try fileManager.createDirectory(at: keg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: unpacked, to: keg)
        let opt = opt(bottle.name)
        try fileManager.createDirectory(at: opt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.removeItem(at: opt)
        try fileManager.createSymbolicLink(atPath: opt.path(percentEncoded: false), withDestinationPath: keg.path(percentEncoded: false))
        try Data(loaded.joined(separator: "\n").utf8).write(to: keg.appending(path: ".ai-studio-poured"))
        return loaded
    }

    /// Rewrites the placeholders in every Mach-O file of the keg and signs it again; other files are left alone.
    /// Gives the formulae whose `opt` folders the files load from.
    @discardableResult
    func relocate(_ keg: URL) async throws -> Set<String> {
        var loaded: Set<String> = []
        let prefixPath = prefix.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let replacements = [("@@HOMEBREW_CELLAR@@", "/" + prefixPath + "/Cellar"), ("@@HOMEBREW_PREFIX@@", "/" + prefixPath)]
        func relocated(_ path: String) -> String {
            replacements.reduce(path) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        }
        let files = FileManager.default.enumerator(at: keg, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])?
            .compactMap { $0 as? URL } ?? []
        for file in files {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  Self.isMachO(file) else { continue }
            let path = file.path(percentEncoded: false)
            // Bottles come read-only; the tools need to write them.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            let loads = try await Self.output("/usr/bin/otool", ["-l", path])
            var arguments: [String] = []
            var lines = loads.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }[...]
            var command = ""
            while let line = lines.popFirst() {
                if line.hasPrefix("cmd ") { command = String(line.dropFirst(4)); continue }
                guard line.hasPrefix("name ") || line.hasPrefix("path "), line.contains("@@HOMEBREW_") else { continue }
                // `name @@HOMEBREW_PREFIX@@/opt/x/lib/libx.dylib (offset 24)`
                var value = String(line.dropFirst(5))
                if let offset = value.range(of: " (offset", options: .backwards) { value = String(value[..<offset.lowerBound]) }
                if let formula = Self.formula(loadedFrom: value) { loaded.insert(formula) }
                switch command {
                case "LC_ID_DYLIB": arguments += ["-id", relocated(value)]
                case "LC_RPATH": arguments += ["-rpath", value, relocated(value)]
                default: arguments += ["-change", value, relocated(value)]
                }
            }
            if !arguments.isEmpty {
                try await Self.run("/usr/bin/install_name_tool", arguments + [path])
            }
            try await Self.run("/usr/bin/codesign", ["--force", "--sign", "-", path])
        }
        return loaded
    }

    /// `openssl@4` in `@@HOMEBREW_PREFIX@@/opt/openssl@4/lib/libssl.3.dylib`.
    static func formula(loadedFrom path: String) -> String? {
        let marker = "@@HOMEBREW_PREFIX@@/opt/"
        guard let range = path.range(of: marker) else { return nil }
        return path[range.upperBound...].split(separator: "/").first.map(String.init)
    }

    static func isMachO(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file), let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        try? handle.close()
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return [0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca].contains(magic)
    }

    private static func run(_ program: String, _ arguments: [String]) async throws {
        _ = try await output(program, arguments)
    }

    private static func output(_ program: String, _ arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let collected = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in collected.append(handle.availableData) }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        collected.append(pipe.fileHandleForReading.readDataToEndOfFile())
        let text = collected.text
        guard status == 0 else {
            throw UpdateError("\((program as NSString).lastPathComponent) failed (\(status)): \(text.prefix(400))")
        }
        return text
    }
}

/// Follows a redirect without the request's Authorization header.
private final class RegistryRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
