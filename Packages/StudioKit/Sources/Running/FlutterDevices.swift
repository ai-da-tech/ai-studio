import Environments
import Foundation

/// Where a Flutter app runs: the devices Flutter sees — this Mac, Chrome, a booted simulator or emulator, a phone
/// on the cable — and the simulators and emulators it can start.
public enum FlutterDevices {
    public struct Device: Identifiable, Sendable, Equatable, Hashable {
        public let id: String
        public let name: String
        /// Flutter's target platform: `darwin`, `web-javascript`, `ios`, `android-arm64`…
        public let platform: String
        public let isEmulator: Bool

        public init(id: String, name: String, platform: String, isEmulator: Bool) {
            self.id = id
            self.name = name
            self.platform = platform
            self.isEmulator = isEmulator
        }

        /// An SF Symbol for the kind of device.
        public var symbol: String {
            if platform.hasPrefix("web") { return "globe" }
            if platform == "darwin" { return "desktopcomputer" }
            if platform.hasPrefix("ios") { return "iphone" }
            if platform.hasPrefix("android") { return "candybarphone" }
            return "display"
        }
    }

    /// A simulator or emulator Flutter can start.
    public struct Emulator: Identifiable, Sendable, Equatable, Hashable {
        public let id: String
        public let name: String
        /// `ios` or `android`.
        public let platform: String
    }

    /// The environment variable the run commands take a chosen device from (`EntryPoints.fromDartPackage`).
    public static let deviceVariable = "STUDIO_FLUTTER_DEVICE"

    public static func devices(in folder: String, on host: any ProjectHost) async throws -> [Device] {
        let result = try await host.run("flutter devices --machine 2>/dev/null", in: folder, timeout: .seconds(90))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return parseDevices(result.output)
    }

    /// The device an app goes to when none was chosen, as VS Code picks one: among those connected, one of a
    /// platform the app is made for (its `macos`, `ios`, `android`, `web`, `linux` folders) — this Mac's desktop
    /// first, then a phone simulator or emulator, then the browser; nil when none fits.
    public static func preferred(among devices: [Device], appFolders: Set<String>) -> Device? {
        func platformFolder(_ device: Device) -> String? {
            switch true {
            case device.platform == "darwin": "macos"
            case device.platform.hasPrefix("ios"): "ios"
            case device.platform.hasPrefix("android"): "android"
            case device.platform.hasPrefix("web"): "web"
            case device.platform.hasPrefix("linux"): "linux"
            default: nil
            }
        }
        let order = ["macos", "ios", "android", "linux", "web"]
        return devices.filter { platformFolder($0).map(appFolders.contains) ?? false }
            .min { order.firstIndex(of: platformFolder($0)!)! < order.firstIndex(of: platformFolder($1)!)! }
    }

    /// `preferred` for the app in `folder` on its host.
    public static func preferred(for folder: String, on host: any ProjectHost) async -> Device? {
        let entries = (try? await host.list(folder)) ?? []
        let folders = Set(entries.filter { $0.hasSuffix("/") }.map { String($0.dropLast()) })
        guard let devices = try? await devices(in: folder, on: host) else { return nil }
        return preferred(among: devices, appFolders: folders)
    }

    public static func emulators(in folder: String, on host: any ProjectHost) async throws -> [Emulator] {
        let result = try await host.run("flutter emulators 2>/dev/null", in: folder, timeout: .seconds(90))
        return parseEmulators(result.output)
    }

    /// Starts the simulator or emulator; it shows among the devices once it has booted.
    public static func launch(_ emulator: Emulator, in folder: String, on host: any ProjectHost) async throws {
        let result = try await host.run("flutter emulators --launch \(RunConfiguration.quote(emulator.id))", in: folder, timeout: .seconds(180))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    static func parseDevices(_ output: String) -> [Device] {
        guard let start = output.firstIndex(of: "["),
              let list = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [[String: Any]] else { return [] }
        return list.compactMap { device in
            guard let id = device["id"] as? String, device["isSupported"] as? Bool != false else { return nil }
            return Device(id: id, name: device["name"] as? String ?? id, platform: device["targetPlatform"] as? String ?? "",
                          isEmulator: device["emulator"] as? Bool ?? false)
        }
    }

    /// `flutter emulators`' table: `id • name • manufacturer • platform`.
    static func parseEmulators(_ output: String) -> [Emulator] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "•").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 4, fields[0] != "Id", !fields[0].isEmpty else { return nil }
            return Emulator(id: fields[0], name: fields[1], platform: fields[3])
        }
    }
}

extension RunConfiguration {
    /// The same configuration with variables set for every step, such as the Flutter device chosen.
    public func setting(_ environment: [String: String]) -> RunConfiguration {
        var copy = self
        copy.steps = steps.map { step in
            var step = step
            step.environment.merge(environment) { _, new in new }
            return step
        }
        return copy
    }
}
