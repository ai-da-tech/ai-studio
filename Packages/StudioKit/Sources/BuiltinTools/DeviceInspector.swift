import Foundation

/// User-initiated operations on a single, explicitly selected device.
public enum DeviceInspector: Sendable, Hashable {
    case android(String), simulator(String), phone(String)

    public enum Operation: Sendable {
        case files, processes, upload(URL), download(URL), install(URL)
    }

    public static func phones() async throws -> [String: String] {
        let devices = try await Devicectl.devices()
        return Dictionary(uniqueKeysWithValues: devices.filter {
            $0.isReachable && ["ios", "ipados"].contains($0.platform.lowercased())
        }.map { ($0.identifier, $0.name + " · " + $0.model) })
    }

    static func relative(_ path: String) throws -> String {
        let parts = path.split(separator: "/")
        guard !parts.contains(".."), !parts.contains("."), !path.contains("\0") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return parts.joined(separator: "/")
    }

    static func shellPath(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func confined(_ path: String, to root: URL) throws -> URL {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        var item = base
        for part in try relative(path).split(separator: "/") {
            item.appendPathComponent(String(part))
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) == nil else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        return item
    }

    static func unpackIPA(_ archive: URL, into directory: URL) async throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let extraction = try await ProcessRunner.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path, "Payload"])
        if extraction.timedOut { throw URLError(.timedOut) }
        guard extraction.status == 0 else { throw CocoaError(.fileReadCorruptFile) }
        let payload = try confined("Payload", to: directory)
        let apps = try manager.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "app" }
        guard apps.count == 1, let app = apps.first,
              try app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return app
    }

    /// Both launchctl and devicectl put the PID first. Ignore inactive services and progress messages.
    public static func processChanges(from previous: String, to current: String) -> [String]? {
        func rows(_ text: String) -> Set<String> {
            Set(text.split(separator: "\n").compactMap { line -> String? in
                let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard fields.count == 2, let pid = Int32(fields[0]), pid > 0 else { return nil }
                return String(pid) + "  " + fields[1].trimmingCharacters(in: .whitespaces)
            })
        }
        let before = rows(previous), after = rows(current)
        guard !before.isEmpty, !after.isEmpty else { return nil }
        return after.subtracting(before).sorted().map { "+ " + $0 }
            + before.subtracting(after).sorted().map { "− " + $0 }
    }

    public func phoneDiagnostics() async throws -> String {
        guard case .phone(let id) = self, !id.isEmpty else { throw CocoaError(.featureUnsupported) }
        guard let device = try await Devicectl.devices().first(where: { $0.identifier == id }),
              ["ios", "ipados"].contains(device.platform.lowercased()) else { throw CocoaError(.fileNoSuchFile) }
        guard device.isReachable else { return device.line }
        let lock = try await ProcessRunner.run("/usr/bin/xcrun", ["devicectl", "device", "info", "lockState", "--device", id],
                                               timeout: .seconds(15))
        if lock.timedOut { throw URLError(.timedOut) }
        guard lock.status == 0 else { throw ToolFailure(lock.output) }
        return device.line + "\n\n" + lock.output
    }

    public func processSnapshot(resources: Bool) async throws -> String {
        guard resources, case .android(let serial) = self else {
            return try await perform(.processes, bundle: "", path: "")
        }
        guard !serial.isEmpty, let sdk = AndroidSDK.find() else { throw ToolFailure(String(localized: "Android SDK not found.")) }
        let result = try await sdk.adb(["shell", "top -b -n 1"], serial: serial, timeout: .seconds(15), limit: 500_000)
        if result.timedOut { throw URLError(.timedOut) }
        guard result.status == 0 else { throw ToolFailure(result.output) }
        return result.output
    }

    public func perform(_ action: Operation, bundle: String, path: String) async throws -> String {
        let result: ProcessOutput
        switch self {
        case .android(let serial):
            guard !serial.isEmpty, let sdk = AndroidSDK.find() else { throw ToolFailure(String(localized: "Android SDK not found.")) }
            let args: [String]
            switch action {
            case .processes: args = ["shell", "ps -A"]
            case .install(let app):
                guard app.pathExtension.lowercased() == "apk" else { throw CocoaError(.fileReadUnsupportedScheme) }
                args = ["install", "-r", app.path]
            case .files: args = ["shell", "ls -laH " + Self.shellPath("/" + (try Self.relative(path)))]
            case .upload(let file): args = ["push", file.path, "/" + (try Self.relative(path + "/" + file.lastPathComponent))]
            case .download(let file):
                let remote = try Self.relative(path)
                guard !remote.isEmpty else { throw CocoaError(.fileReadInvalidFileName) }
                args = ["pull", "/" + remote, file.path]
            }
            result = try await sdk.adb(args, serial: serial, timeout: .seconds(180), limit: 500_000)
        case .phone(let id), .simulator(let id):
            guard !id.isEmpty else { throw CocoaError(.fileNoSuchFile) }
            let physical = self == .phone(id)
            let args: [String]
            switch action {
            case .processes:
                args = physical ? ["devicectl", "device", "info", "processes", "--device", id]
                    : ["simctl", "spawn", id, "launchctl", "list"]
            case .install(let app):
                if physical && app.pathExtension.lowercased() == "ipa" {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let extracted = try await Self.unpackIPA(app, into: directory)
                    return try await perform(.install(extracted), bundle: bundle, path: path)
                }
                guard app.pathExtension.lowercased() == "app" else { throw CocoaError(.fileReadUnsupportedScheme) }
                args = physical ? ["devicectl", "device", "install", "app", "--device", id, app.path]
                    : ["simctl", "install", id, app.path]
            default:
                guard bundle.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]+/) != nil else { throw CocoaError(.fileReadInvalidFileName) }
                let relative = try Self.relative(path)
                if case .download = action, relative.isEmpty { throw CocoaError(.fileReadInvalidFileName) }
                if physical {
                    let domain = ["--device", id, "--domain-type", "appDataContainer", "--domain-identifier", bundle]
                    let command: [String]
                    switch action {
                    case .files:
                        command = ["info", "files", "--no-recurse"] + (relative.isEmpty ? [] : ["--subdirectory", relative])
                    case .upload(let file):
                        let target = try Self.relative(relative + "/" + file.lastPathComponent)
                        command = ["copy", "to", "--source", file.path, "--destination", target]
                    case .download(let file):
                        command = ["copy", "from", "--source", relative, "--destination", file.path]
                    default: throw CocoaError(.featureUnsupported)
                    }
                    args = ["devicectl", "device"] + command + domain
                } else {
                    let container = try await Simctl.run(["get_app_container", id, bundle, "data"])
                    let root = container.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard container.status == 0, !container.timedOut, root.hasPrefix("/"), !root.contains("\n"),
                          UUID(uuidString: URL(fileURLWithPath: root).lastPathComponent) != nil else {
                        throw ToolFailure(container.output)
                    }
                    let item = try Self.confined(relative, to: URL(fileURLWithPath: root))
                    let manager = FileManager.default
                    switch action {
                    case .files:
                        return try manager.contentsOfDirectory(at: item, includingPropertiesForKeys: [.isDirectoryKey])
                            .map { $0.lastPathComponent + ($0.hasDirectoryPath ? "/" : "") }.sorted().joined(separator: "\n")
                    case .upload(let file):
                        try manager.copyItem(at: file, to: item.appendingPathComponent(file.lastPathComponent))
                    case .download(let file):
                        guard try item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw CocoaError(.fileReadUnsupportedScheme)
                        }
                        try manager.copyItem(at: item, to: file)
                    default: throw CocoaError(.featureUnsupported)
                    }
                    return ""
                }
            }
            result = try await ProcessRunner.run("/usr/bin/xcrun", args, timeout: .seconds(180), limit: 500_000)
        }
        if result.timedOut { throw URLError(.timedOut) }
        guard result.status == 0 else { throw ToolFailure(result.output.isEmpty ? URLError(.unknown).localizedDescription : result.output) }
        return result.output
    }
}
