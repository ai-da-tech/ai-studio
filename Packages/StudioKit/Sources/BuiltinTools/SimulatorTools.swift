import AgentKit
import AppKit
import Foundation

/// iOS, iPadOS, watchOS and visionOS simulators on this Mac, through `xcrun simctl`: an agent in any of a project's
/// places — this Mac, an SSH host, a sandbox — can start one, put an app built on this Mac on it, run it and read
/// its screen. Simulators start without a window, so nothing comes in front of the user. Anything that changes a
/// simulator goes through the permission gate; looking at one doesn't.
public struct SimulatorTools: Sendable {
    /// AXe, when installed: with it agents tap, type, swipe and read the screen's accessibility tree.
    let axe: AXe?

    public init(axe: URL? = nil) {
        self.axe = axe.map(AXe.init)
    }

    /// Whether this Mac has Xcode, which brings the simulators.
    public static let isAvailable: Bool = {
        if let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], developer.contains(".app/") { return true }
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        return apps.contains { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }
    }()

    public var all: [any Tool] {
        var tools: [any Tool] = [ListSimulatorsTool(), BootSimulatorTool(), InstallOnSimulatorTool(), LaunchOnSimulatorTool(),
                                 OpenURLOnSimulatorTool(), SimulatorScreenTool(), ShutDownSimulatorTool()]
        if let axe {
            tools += [SimulatorUITool(axe: axe), SimulatorTapTool(axe: axe), SimulatorTypeTool(axe: axe), SimulatorSwipeTool(axe: axe), SimulatorButtonTool(axe: axe)] as [any Tool]
        }
        return tools
    }
}

// MARK: Devices

/// A simulator as `simctl list -j` gives it.
struct SimulatorDevice: Equatable, Sendable {
    let udid: String
    let name: String
    let runtime: String
    let state: String
    /// `com.apple.CoreSimulator.SimRuntime.iOS-26-4`, to make another like it.
    var runtimeIdentifier = ""
    /// `com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro`.
    var deviceType = ""

    var isBooted: Bool { state == "Booted" }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-26-4` → `iOS 26.4`.
    static func runtimeName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        guard let dash = last.firstIndex(of: "-") else { return last }
        return last[..<dash] + " " + last[last.index(after: dash)...].replacingOccurrences(of: "-", with: ".")
    }

    /// The available simulators, newest runtime first.
    static func parse(_ json: Data) throws -> [SimulatorDevice] {
        let list = try JSONValue(json: json)
        guard case .object(let runtimes)? = list["devices"] else { return [] }
        var devices: [SimulatorDevice] = []
        for (runtime, entries) in runtimes {
            for entry in entries.arrayValue ?? [] where entry["isAvailable"] != .bool(false) {
                guard let udid = entry["udid"]?.stringValue, let name = entry["name"]?.stringValue else { continue }
                devices.append(SimulatorDevice(udid: udid, name: name, runtime: runtimeName(runtime), state: entry["state"]?.stringValue ?? "Unknown",
                                               runtimeIdentifier: runtime, deviceType: entry["deviceTypeIdentifier"]?.stringValue ?? ""))
            }
        }
        return devices.sorted { a, b in
            let order = a.runtime.compare(b.runtime, options: .numeric)
            return order == .orderedSame ? a.name < b.name : order == .orderedDescending
        }
    }

    /// The device `query` names: its UDID, `booted`, or a name — the booted one of that name first, then the
    /// newest runtime's; `iPhone 17 Pro (iOS 26.2)` picks the runtime too, unless the name itself ends so (`iPad Air (M3)`).
    static func find(_ query: String, in devices: [SimulatorDevice]) -> SimulatorDevice? {
        let query = query.trimmingCharacters(in: .whitespaces)
        if let exact = devices.first(where: { $0.udid.caseInsensitiveCompare(query) == .orderedSame }) { return exact }
        if query.lowercased() == "booted" { return devices.first(where: \.isBooted) }
        let whole = devices.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
        if !whole.isEmpty { return whole.first(where: \.isBooted) ?? whole.first }
        var name = query
        var runtime: String?
        if query.hasSuffix(")"), let open = query.lastIndex(of: "(") {
            name = query[..<open].trimmingCharacters(in: .whitespaces)
            runtime = String(query[query.index(after: open)..<query.index(before: query.endIndex)])
        }
        let named = devices.filter { device in
            device.name.caseInsensitiveCompare(name) == .orderedSame
                && (runtime.map { device.runtime.caseInsensitiveCompare($0) == .orderedSame } ?? true)
        }
        return named.first(where: \.isBooted) ?? named.first
    }

    var line: String { "\(name) (\(runtime)) — \(state) — \(udid)" }
}

enum Simctl {
    static func run(_ arguments: [String], timeout: Duration = .seconds(60)) async throws -> ProcessOutput {
        try await ProcessRunner.run("/usr/bin/xcrun", ["simctl"] + arguments, timeout: timeout)
    }

    static func devices() async throws -> [SimulatorDevice] {
        let result = try await run(["list", "devices", "available", "-j"])
        guard result.status == 0 else { throw ToolFailure(result.output.isEmpty ? "simctl couldn’t list the simulators; is Xcode installed?" : result.output) }
        return try SimulatorDevice.parse(Data(result.output.utf8))
    }

    static func device(_ arguments: JSONValue) async throws -> SimulatorDevice {
        let query = arguments.optionalString("device") ?? "booted"
        let devices = try await devices()
        guard let device = SimulatorDevice.find(query, in: devices) else {
            if query == "booted" { throw ToolFailure("No simulator is running; start one with simulator_boot.") }
            throw ToolFailure("No simulator named \(query). Those here: " + devices.prefix(12).map(\.name).joined(separator: ", "))
        }
        return device
    }

    static func failure(_ result: ProcessOutput, _ fallback: String) -> ToolResult {
        ToolResult(result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : clippedOutput(result.output), isError: true)
    }
}

private let deviceProperty = ("device", "string", "The simulator: a name such as \"iPhone 17 Pro\" (optionally with its runtime, \"iPhone 17 Pro (iOS 26.2)\"), a UDID, or \"booted\" for the running one (the default).")

// MARK: Tools

struct ListSimulatorsTool: Tool {
    let spec = ToolSpec(
        name: "simulators",
        description: "List this Mac's simulators (iPhone, iPad, Watch, Vision): name, runtime, whether running, and UDID; running ones first.",
        inputSchema: schema([], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let devices = try await Simctl.devices()
        guard !devices.isEmpty else { return ToolResult("No simulators. Add runtimes in Xcode → Settings → Components.") }
        let ordered = devices.filter(\.isBooted) + devices.filter { !$0.isBooted }
        return ToolResult(ordered.map(\.line).joined(separator: "\n"))
    }
}

struct BootSimulatorTool: Tool {
    let spec = ToolSpec(
        name: "simulator_boot",
        description: "Start a simulator, without a window, and wait until it is ready.",
        inputSchema: schema([deviceProperty], required: ["device"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await Simctl.device(arguments)
        if device.isBooted { return ToolResult("\(device.name) (\(device.runtime)) is already running.") }
        let boot = try await Simctl.run(["boot", device.udid], timeout: .seconds(120))
        guard boot.status == 0 else { return Simctl.failure(boot, "Couldn’t start \(device.name).") }
        let ready = try await Simctl.run(["bootstatus", device.udid], timeout: .seconds(240))
        guard ready.status == 0 else { return Simctl.failure(ready, "\(device.name) started but didn’t finish booting.") }
        return ToolResult("\(device.name) (\(device.runtime)) is running: \(device.udid).")
    }
}

struct ShutDownSimulatorTool: Tool {
    let spec = ToolSpec(
        name: "simulator_shutdown",
        description: "Shut a running simulator down.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await Simctl.device(arguments)
        guard device.isBooted else { return ToolResult("\(device.name) isn’t running.") }
        let result = try await Simctl.run(["shutdown", device.udid])
        return result.status == 0 ? ToolResult("\(device.name) is shut down.") : Simctl.failure(result, "Couldn’t shut \(device.name) down.")
    }
}

struct InstallOnSimulatorTool: Tool {
    let spec = ToolSpec(
        name: "simulator_install",
        description: "Install an app built for the simulator (a .app folder on this Mac, such as DerivedData/…/Build/Products/Debug-iphonesimulator/My.app) on a running simulator. Gives its bundle ID.",
        inputSchema: schema([("app", "string", "Path to the .app on this Mac."), deviceProperty], required: ["app"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let app = resolvePath(try arguments.string("app"))
        guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.path(percentEncoded: false)) else {
            throw ToolFailure("No .app at \(app.path(percentEncoded: false)) on this Mac. A project elsewhere builds it here through Xcode, or copies it here first.")
        }
        let device = try await Simctl.device(arguments)
        let result = try await Simctl.run(["install", device.udid, app.path(percentEncoded: false)], timeout: .seconds(180))
        guard result.status == 0 else { return Simctl.failure(result, "Couldn’t install \(app.lastPathComponent).") }
        let bundle = Bundle(url: app)?.bundleIdentifier.map { " Bundle ID: \($0)." } ?? ""
        return ToolResult("Installed \(app.lastPathComponent) on \(device.name).\(bundle)")
    }
}

struct LaunchOnSimulatorTool: Tool {
    let spec = ToolSpec(
        name: "simulator_launch",
        description: "Launch an installed app on a running simulator by its bundle ID, restarting it if it runs; optional launch arguments.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "bundle_id": .object(["type": .string("string"), "description": .string("Such as com.example.MyApp.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
                "arguments": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Launch arguments for the app.")]),
            ]),
            "required": .array([.string("bundle_id")]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let bundle = try arguments.string("bundle_id")
        let device = try await Simctl.device(arguments)
        let extra = (arguments["arguments"]?.arrayValue ?? []).compactMap(\.stringValue)
        let result = try await Simctl.run(["launch", "--terminate-running-process", device.udid, bundle] + extra)
        guard result.status == 0 else { return Simctl.failure(result, "Couldn’t launch \(bundle).") }
        return ToolResult("Launched on \(device.name): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
}

struct OpenURLOnSimulatorTool: Tool {
    let spec = ToolSpec(
        name: "simulator_open_url",
        description: "Open a URL on a running simulator: a web page in Safari, or a deep link into an app.",
        inputSchema: schema([("url", "string", "Such as https://example.com or myapp://item/42."), deviceProperty], required: ["url"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let url = try arguments.string("url")
        let device = try await Simctl.device(arguments)
        let result = try await Simctl.run(["openurl", device.udid, url])
        return result.status == 0 ? ToolResult("Opened \(url) on \(device.name).") : Simctl.failure(result, "Couldn’t open \(url).")
    }
}

struct SimulatorScreenTool: Tool {
    let spec = ToolSpec(
        name: "simulator_screen",
        description: "Read a running simulator's screen: takes a screenshot of it alone, saves it as a PNG on this Mac, and gives it as a picture with the text on it, top to bottom.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await Simctl.device(arguments)
        guard device.isBooted else { throw ToolFailure("\(device.name) isn’t running; start it with simulator_boot.") }
        let file = FileManager.default.temporaryDirectory.appending(path: "simulator-\(device.udid.prefix(8))-\(Int(Date.now.timeIntervalSince1970)).png")
        let shot = try await Simctl.run(["io", device.udid, "screenshot", "--type=png", file.path(percentEncoded: false)])
        guard shot.status == 0 else { return Simctl.failure(shot, "Couldn’t take a screenshot of \(device.name).") }
        guard let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ToolFailure("The screenshot of \(device.name) couldn’t be read.")
        }
        let text = try await ScreenshotTool.recognizeText(in: image)
        return ToolResult("Screenshot of \(device.name) (\(image.width)×\(image.height)): \(file.path(percentEncoded: false))\n\n" + (text.isEmpty ? "No text on screen." : truncated(text)),
                          images: MessageAttachments.image(image).map { [$0] } ?? [])
    }
}
