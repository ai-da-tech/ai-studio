import AgentKit
import Foundation

/// iPhones, iPads, Watches and other devices paired with this Mac, through Apple's `xcrun devicectl` and its JSON,
/// which Apple keeps stable: an agent lists them, installs an app built on this Mac and launches it. Installing and
/// launching go through the permission gate.
public struct DeviceTools: Sendable {
    public init() {}

    public var all: [any Tool] { [ListDevicesTool(), InstallOnDeviceTool(), LaunchOnDeviceTool()] }
}

/// A device as `devicectl list devices` gives it; simulators left out.
struct PairedDevice: Equatable, Sendable {
    let identifier: String
    let name: String
    let platform: String
    let model: String
    let osVersion: String?
    let transport: String?
    let pairing: String?
    let tunnel: String?

    /// Connected now, by cable or over the network.
    var isReachable: Bool { tunnel == "connected" || transport == "wired" }

    var line: String {
        var parts = ["\(name) — \(model), \(platform)\(osVersion.map { " \($0)" } ?? "")"]
        parts.append([transport, pairing, tunnel.map { "tunnel \($0)" }].compactMap { $0 }.joined(separator: ", "))
        parts.append(identifier)
        return parts.joined(separator: " — ")
    }

    static func parse(_ json: Data) throws -> [PairedDevice] {
        let object = try JSONValue(json: json)
        let devices = object["result"]?["devices"]?.arrayValue ?? []
        return devices.compactMap { device in
            let hardware = device["hardwareProperties"]
            guard hardware?["reality"]?.stringValue != "simulated", let identifier = device["identifier"]?.stringValue else { return nil }
            let properties = device["deviceProperties"]
            let connection = device["connectionProperties"]
            return PairedDevice(
                identifier: identifier,
                name: properties?["name"]?.stringValue ?? identifier,
                platform: hardware?["platform"]?.stringValue ?? "",
                model: hardware?["marketingName"]?.stringValue ?? hardware?["productType"]?.stringValue ?? hardware?["deviceType"]?.stringValue ?? "",
                osVersion: properties?["osVersionNumber"]?.stringValue,
                transport: connection?["transportType"]?.stringValue,
                pairing: connection?["pairingState"]?.stringValue,
                tunnel: connection?["tunnelState"]?.stringValue
            )
        }
    }
}

enum Devicectl {
    /// Runs `devicectl` with its JSON written to a file, which is what Apple keeps stable; gives the JSON, or what
    /// it said when it failed.
    static func run(_ arguments: [String], timeout: Duration = .seconds(120)) async throws -> (status: Int32, json: Data?, output: String) {
        let file = FileManager.default.temporaryDirectory.appending(path: "devicectl-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await ProcessRunner.run("/usr/bin/xcrun", ["devicectl"] + arguments + ["--json-output", file.path(percentEncoded: false)], timeout: timeout)
        return (result.status, try? Data(contentsOf: file), result.output)
    }

    static func devices() async throws -> [PairedDevice] {
        let result = try await run(["list", "devices"], timeout: .seconds(60))
        guard result.status == 0, let json = result.json else {
            throw ToolFailure(result.output.isEmpty ? "devicectl couldn’t list the devices; is Xcode installed?" : clippedOutput(result.output))
        }
        return try PairedDevice.parse(json)
    }

    static func device(_ query: String) async throws -> PairedDevice {
        let devices = try await devices()
        let wanted = query.trimmingCharacters(in: .whitespaces)
        guard let device = devices.first(where: { $0.identifier.caseInsensitiveCompare(wanted) == .orderedSame })
            ?? devices.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw ToolFailure("No device named \(wanted). Those paired: " + (devices.isEmpty ? "none" : devices.map(\.name).joined(separator: ", ")))
        }
        return device
    }

    static func failure(_ output: String, _ fallback: String) -> ToolResult {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(text.isEmpty ? fallback : clippedOutput(text), isError: true)
    }
}

private let deviceProperty = ("device", "string", "The device's name, as devices lists it, or its identifier.")

struct ListDevicesTool: Tool {
    let spec = ToolSpec(
        name: "devices",
        description: "List the iPhones, iPads, Watches and other devices paired with this Mac (not simulators): name, model, OS, how they're connected, and identifier.",
        inputSchema: schema([], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let devices = try await Devicectl.devices()
        guard !devices.isEmpty else { return ToolResult("No devices are paired with this Mac. Connect one by cable and trust this Mac on it.") }
        return ToolResult((devices.filter(\.isReachable) + devices.filter { !$0.isReachable }).map(\.line).joined(separator: "\n"))
    }
}

struct InstallOnDeviceTool: Tool {
    let spec = ToolSpec(
        name: "device_install",
        description: "Install an app built and signed for a device (a .app folder on this Mac, such as DerivedData/…/Build/Products/Debug-iphoneos/My.app) on a paired device.",
        inputSchema: schema([("app", "string", "Path to the .app on this Mac."), deviceProperty], required: ["app", "device"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let app = resolvePath(try arguments.string("app"))
        guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.path(percentEncoded: false)) else {
            throw ToolFailure("No .app at \(app.path(percentEncoded: false)) on this Mac.")
        }
        let device = try await Devicectl.device(try arguments.string("device"))
        let result = try await Devicectl.run(["device", "install", "app", "--device", device.identifier, app.path(percentEncoded: false)], timeout: .seconds(600))
        guard result.status == 0 else { return Devicectl.failure(result.output, "Couldn’t install \(app.lastPathComponent) on \(device.name).") }
        let bundle = Bundle(url: app)?.bundleIdentifier.map { " Bundle ID: \($0)." } ?? ""
        return ToolResult("Installed \(app.lastPathComponent) on \(device.name).\(bundle)")
    }
}

struct LaunchOnDeviceTool: Tool {
    let spec = ToolSpec(
        name: "device_launch",
        description: "Launch an installed app on a paired device by its bundle ID, ending it first if it runs; optional launch arguments. The device must be unlocked.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "bundle_id": .object(["type": .string("string"), "description": .string("Such as com.example.MyApp.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
                "arguments": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Launch arguments for the app.")]),
            ]),
            "required": .array([.string("bundle_id"), .string("device")]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let bundle = try arguments.string("bundle_id")
        let device = try await Devicectl.device(try arguments.string("device"))
        let extra = (arguments["arguments"]?.arrayValue ?? []).compactMap(\.stringValue)
        let result = try await Devicectl.run(["device", "process", "launch", "--terminate-existing", "--device", device.identifier, bundle] + extra, timeout: .seconds(180))
        guard result.status == 0 else { return Devicectl.failure(result.output, "Couldn’t launch \(bundle) on \(device.name).") }
        return ToolResult("Launched \(bundle) on \(device.name).")
    }
}
