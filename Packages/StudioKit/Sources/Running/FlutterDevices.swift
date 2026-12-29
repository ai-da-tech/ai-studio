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

        /// Flutter reports a runtime device ID distinct from the emulator's launch ID.
        public func launchedDevice(in devices: [Device], excluding previous: Set<String>) -> Device? {
            let candidates = devices.filter {
                $0.isEmulator && !previous.contains($0.id)
                    && (FlutterMacDevice.id($0.id) != nil) == (FlutterMacDevice.id(id) != nil)
                    && ($0.platform == platform || $0.platform.hasPrefix(platform + "-"))
            }
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    /// The environment variable the run commands take a chosen device from (`EntryPoints.fromDartPackage`).
    public static let deviceVariable = "STUDIO_FLUTTER_DEVICE"

    public static func devices(in folder: String, on host: any ProjectHost) async throws -> [Device] {
        let result = try await host.run("flutter devices --machine 2>/dev/null", in: folder, timeout: .seconds(90))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let devices = parseDevices(result.output)
        guard !(host is LocalHost) else { return devices }
        // Elsewhere — a sandbox, a container, an SSH host — the phones, simulators, emulators and this Mac's desktop
        // are this Mac's: the app runs on a copy here (`FlutterMacDevice`).
        let mac = await macDevices()
        guard !devices.contains(where: { $0.platform.hasPrefix("web") }) else { return devices + mac }
        // A sandbox or container has no browser: its web apps debug in Chrome on this Mac, or in the Chromium
        // kit's browser there, through the debugger's bridge.
        let chromium = try? await host.run("test -x \(bridgedChromium)", in: "/", timeout: .seconds(20))
        return devices + [Device(id: macChromeDevice, name: String(localized: "Chrome on this Mac"), platform: "web-javascript", isEmulator: false)]
            + (chromium?.status == 0 ? [Device(id: hostChromiumDevice, name: String(localized: "Chromium here, shown on this Mac"), platform: "web-javascript", isEmulator: false)] : [])
            + mac
    }

    /// The devices Flutter on this Mac sees, but the browsers (a web app runs where the project is), named as a
    /// project elsewhere takes them; none when this Mac has no Flutter.
    static func macDevices() async -> [Device] {
        guard let result = try? await LocalHost().run("flutter devices --machine 2>/dev/null", in: NSHomeDirectory(), timeout: .seconds(90)),
              result.status == 0 else { return [] }
        return parseDevices(result.output).filter { !$0.platform.hasPrefix("web") }.map {
            Device(id: FlutterMacDevice.named($0.id), name: String(localized: "\($0.name) — this Mac"), platform: $0.platform, isEmulator: $0.isEmulator)
        }
    }

    /// The bridged browsers' ids, as the debugger knows them.
    public static let macChromeDevice = "ai-studio-mac-chrome"
    public static let hostChromiumDevice = "ai-studio-host-chromium"
    static let bridgedChromium = "/usr/local/lib/ai-studio/chromium/chrome"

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
        // A project elsewhere goes to a device of this Mac's only when one is chosen: that runs it on the Mac.
        return preferred(among: devices.filter { FlutterMacDevice.id($0.id) == nil }, appFolders: folders)
    }

    public static func emulators(in folder: String, on host: any ProjectHost) async throws -> [Emulator] {
        let result = try await host.run("flutter emulators 2>/dev/null", in: folder, timeout: .seconds(90))
        let own = parseEmulators(result.output)
        guard !(host is LocalHost) else { return own }
        // Simulators and emulators start on this Mac.
        let mac = (try? await LocalHost().run("flutter emulators 2>/dev/null", in: NSHomeDirectory(), timeout: .seconds(90))).map { parseEmulators($0.output) } ?? []
        return own + mac.map { Emulator(id: FlutterMacDevice.named($0.id), name: String(localized: "\($0.name) — this Mac"), platform: $0.platform) }
    }

    /// Starts the simulator or emulator; it shows among the devices once it has booted.
    public static func launch(_ emulator: Emulator, in folder: String, on host: any ProjectHost) async throws {
        if let id = FlutterMacDevice.id(emulator.id) {
            let result = try await LocalHost().run("flutter emulators --launch \(RunConfiguration.quote(id))", in: NSHomeDirectory(), timeout: .seconds(180))
            guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return
        }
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

/// A device of this Mac's offered to a project elsewhere: its id with a prefix, so running and debugging on it know
/// to go to a copy of the project here.
public enum FlutterMacDevice {
    public static let prefix = "ai-studio-mac:"

    public static func named(_ id: String) -> String { prefix + id }

    /// Flutter's own id of a device of this Mac's; nil for any other.
    public static func id(_ device: String) -> String? {
        device.hasPrefix(prefix) ? String(device.dropFirst(prefix.count)) : nil
    }
}

extension RunConfiguration {
    /// The device the run's app goes to: the one chosen for it, or `-d`/`--device-id` in its command.
    public var device: String? {
        if let chosen = steps.lazy.compactMap({ $0.environment[FlutterDevices.deviceVariable] }).first(where: { !$0.isEmpty }) { return chosen }
        for step in steps {
            if let match = step.command.firstMatch(of: /(?:^|\s)(?:-d|--device-id)(?:\s+|=)(?:'([^']*)'|"([^"]*)"|([^\s'"]+))/) {
                return String(match.1 ?? match.2 ?? match.3 ?? "")
            }
        }
        return nil
    }

    /// The commands and their environments' values: where a run names the addresses its program calls.
    public var texts: [String] {
        steps.flatMap { step in [step.command] + step.environment.keys.sorted().map { step.environment[$0]! } }
    }

    /// Runs on a device of this Mac's chosen for a project elsewhere: a Flutter app then runs from a copy here.
    public var goesToMacDevice: Bool {
        steps.contains { $0.environment[FlutterDevices.deviceVariable].flatMap(FlutterMacDevice.id) != nil }
    }

    /// The configuration moved to `copy`, a copy on this Mac of the repository at `folder` where the project is:
    /// each step's folder and the paths in its command under the copy, a device of the Mac's by its own id.
    public func onMacCopy(_ copy: String, of folder: String) -> RunConfiguration {
        func moved(_ text: String) -> String {
            text == folder ? copy : text.replacingOccurrences(of: folder + "/", with: copy + "/")
                .replacingOccurrences(of: "'" + folder + "'", with: "'" + copy + "'")
                .replacingOccurrences(of: "\"" + folder + "\"", with: "\"" + copy + "\"")
        }
        var made = self
        made.steps = steps.map { step in
            var step = step
            step.folder = moved(step.folder)
            step.command = moved(step.command)
            if let device = step.environment[FlutterDevices.deviceVariable], let own = FlutterMacDevice.id(device) {
                step.environment[FlutterDevices.deviceVariable] = own
            }
            return step
        }
        return made
    }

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
