import AgentKit
import AppKit
import Foundation

/// Android emulators and devices on this Mac, through the Android SDK the user has (Android Studio's, or
/// `ANDROID_HOME`): an agent starts an emulator without a window, installs an APK, launches it, reads the screen —
/// a screenshot with its text, or the UI tree with the point to tap — and taps, types, swipes and presses keys,
/// and reads the log. Everything that changes a device goes through the gate; looking doesn't.
public struct AndroidTools: Sendable {
    let sdk: AndroidSDK
    /// For a project elsewhere — a sandbox, a container, an SSH host — brings a file built there (an APK) to this
    /// Mac and gives where it is here: the same path on this Mac may hold an older one.
    var fetch: (@Sendable (String) async throws -> URL)?

    /// The tools, when this Mac has adb.
    public static func available() -> AndroidTools? {
        AndroidSDK.find().map { AndroidTools(sdk: $0) }
    }

    /// Where android_build runs Gradle: the project's folder here, or a copy of the task's working copy elsewhere.
    var place: XcodeTools?

    /// The tools building with Gradle on this Mac, in the project's folder or the copy `place` gives.
    public func building(in place: XcodeTools) -> AndroidTools {
        var tools = self
        tools.place = place
        return tools
    }

    /// The tools for a project elsewhere, taking APKs from there.
    public func fetching(_ fetch: @escaping @Sendable (String) async throws -> URL) -> AndroidTools {
        var tools = self
        tools.fetch = fetch
        return tools
    }

    public var all: [any Tool] {
        [AndroidDevicesTool(sdk: sdk), AndroidBootTool(sdk: sdk), AndroidShutdownTool(sdk: sdk), AndroidInstallTool(sdk: sdk, fetch: fetch),
         AndroidLaunchTool(sdk: sdk), AndroidScreenTool(sdk: sdk), AndroidUITool(sdk: sdk), AndroidTapTool(sdk: sdk),
         AndroidTypeTool(sdk: sdk), AndroidSwipeTool(sdk: sdk), AndroidPressTool(sdk: sdk), AndroidLogTool(sdk: sdk)]
            + (place.map { [AndroidBuildTool(sdk: sdk, place: $0)] } ?? [])
    }
}

/// Where adb and the emulator are: the SDK `ANDROID_HOME` or `ANDROID_SDK_ROOT` names, else Android Studio's in
/// ~/Library/Android/sdk; adb from Homebrew if the SDK has none.
struct AndroidSDK: Sendable {
    let adb: String
    let emulator: String?

    /// The SDK's folder: above its platform-tools or emulator; nil for Homebrew's adb alone.
    var root: String? {
        for tool in [adb, emulator].compactMap({ $0 }) {
            let parent = ((tool as NSString).deletingLastPathComponent as NSString)
            if ["platform-tools", "emulator"].contains(parent.lastPathComponent) { return parent.deletingLastPathComponent }
        }
        return nil
    }

    static func find(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> AndroidSDK? {
        let files = FileManager.default
        let roots = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], "\(home)/Library/Android/sdk"].compactMap { $0 }
        let root = roots.first { files.isExecutableFile(atPath: "\($0)/platform-tools/adb") || files.isExecutableFile(atPath: "\($0)/emulator/emulator") }
        let adb = root.map { "\($0)/platform-tools/adb" }.flatMap { files.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"].first { files.isExecutableFile(atPath: $0) }
        guard let adb else { return nil }
        let emulator = root.map { "\($0)/emulator/emulator" }.flatMap { files.isExecutableFile(atPath: $0) ? $0 : nil }
        return AndroidSDK(adb: adb, emulator: emulator)
    }

    func adb(_ arguments: [String], serial: String? = nil, timeout: Duration = .seconds(60), limit: Int = 100_000) async throws -> ProcessOutput {
        try await ProcessRunner.run(adb, (serial.map { ["-s", $0] } ?? []) + arguments, timeout: timeout, limit: limit)
    }

    /// The emulators' names (AVDs) on this Mac.
    func avds() async -> [String] {
        guard let emulator, let result = try? await ProcessRunner.run(emulator, ["-list-avds"], timeout: .seconds(30)) else { return [] }
        return result.output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains(" ") && !$0.hasPrefix("INFO") }
    }

    /// The devices adb sees, with the AVD each emulator runs.
    func devices() async throws -> [AndroidDevice] {
        let result = try await adb(["devices", "-l"], timeout: .seconds(30))
        guard result.status == 0 else { throw ToolFailure("adb couldn’t list the devices: \(clippedOutput(result.output, limit: 2000))") }
        var devices = AndroidDevice.parse(result.output)
        for index in devices.indices where devices[index].isEmulator && devices[index].state == "device" {
            let name = try? await adb(["emu", "avd", "name"], serial: devices[index].serial, timeout: .seconds(10))
            devices[index].avd = name?.output.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return devices
    }

    /// The device `query` names — a serial, an AVD or a model — or the only one running.
    func device(_ query: String?) async throws -> AndroidDevice {
        let devices = try await devices().filter { $0.state == "device" }
        guard let query, !query.isEmpty else {
            guard let first = devices.first else { throw ToolFailure("No Android device or emulator is running; start one with android_boot.") }
            return first
        }
        let found = devices.first { $0.serial == query }
            ?? devices.first { $0.avd?.caseInsensitiveCompare(query) == .orderedSame }
            ?? devices.first { $0.model?.replacingOccurrences(of: "_", with: " ").caseInsensitiveCompare(query.replacingOccurrences(of: "_", with: " ")) == .orderedSame }
        guard let found else {
            throw ToolFailure("No running device \(query). Running: " + (devices.isEmpty ? "none" : devices.map(\.title).joined(separator: ", ")))
        }
        return found
    }

    /// The screen's size in pixels, as `wm size` gives it (the override when there is one).
    func screenSize(_ serial: String) async throws -> (Int, Int) {
        let result = try await adb(["shell", "wm", "size"], serial: serial)
        guard let size = Self.size(inWM: result.output) else { throw ToolFailure("Couldn’t read the screen's size: \(clippedOutput(result.output, limit: 500))") }
        return size
    }

    static func size(inWM output: String) -> (Int, Int)? {
        let sizes = output.split(whereSeparator: \.isNewline).compactMap { line -> (Int, Int)? in
            guard let colon = line.lastIndex(of: ":") else { return nil }
            let parts = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Int($0) }
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        return sizes.last
    }

    /// The screen's UI tree from uiautomator.
    func hierarchy(_ serial: String) async throws -> [AndroidNode] {
        let path = "/sdcard/ai-studio-ui.xml"
        var dump = try await adb(["shell", "uiautomator", "dump", path], serial: serial, timeout: .seconds(60))
        // Right after a boot or while a screen changes uiautomator finds no root for a moment.
        for _ in 0..<4 where !dump.output.contains("dumped") {
            try await Task.sleep(for: .seconds(1.5))
            dump = try await adb(["shell", "uiautomator", "dump", path], serial: serial, timeout: .seconds(60))
        }
        guard dump.status == 0, dump.output.contains("dumped") else { throw ToolFailure("uiautomator couldn’t read the screen: \(clippedOutput(dump.output, limit: 2000))") }
        let xml = try await adb(["exec-out", "cat", path], serial: serial, limit: 20_000_000)
        return AndroidNode.parse(Data(xml.output.utf8))
    }
}

struct AndroidDevice: Equatable, Sendable {
    let serial: String
    let state: String
    let model: String?
    var avd: String?

    var isEmulator: Bool { serial.hasPrefix("emulator-") }
    var title: String { avd ?? model?.replacingOccurrences(of: "_", with: " ") ?? serial }

    /// `adb devices -l`: a serial, its state, then `key:value` pairs.
    static func parse(_ output: String) -> [AndroidDevice] {
        output.split(whereSeparator: \.isNewline).dropFirst().compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 2, !line.hasPrefix("*") else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            return AndroidDevice(serial: fields[0], state: fields[1], model: model)
        }
    }
}

/// An element of the screen, as uiautomator dumps it; bounds in pixels.
struct AndroidNode: Equatable, Sendable {
    let kind: String
    let text: String
    let label: String
    let id: String
    let bounds: (x1: Int, y1: Int, x2: Int, y2: Int)
    let enabled: Bool
    let depth: Int

    static func == (a: AndroidNode, b: AndroidNode) -> Bool {
        a.kind == b.kind && a.text == b.text && a.label == b.label && a.id == b.id && a.bounds == b.bounds && a.enabled == b.enabled && a.depth == b.depth
    }

    var center: (Int, Int) { ((bounds.x1 + bounds.x2) / 2, (bounds.y1 + bounds.y2) / 2) }
    /// The resource ID without its package: `com.example:id/login` → `login`.
    var shortID: String { id.split(separator: "/").last.map(String.init) ?? id }

    var line: String {
        var text = kind
        if !label.isEmpty { text += " “\(Self.oneLine(label))”" }
        if !self.text.isEmpty && self.text != label { text += " = “\(Self.oneLine(self.text))”" }
        if !id.isEmpty { text += " #\(shortID)" }
        if !enabled { text += " (disabled)" }
        let (x, y) = center
        return text + " [\(bounds.x1),\(bounds.y1) \(bounds.x2 - bounds.x1)×\(bounds.y2 - bounds.y1)] tap \(x),\(y)"
    }

    /// Whether `query` names it: its text, its description or its resource ID.
    func matches(_ query: String) -> Bool {
        [text, label].contains { $0.caseInsensitiveCompare(query) == .orderedSame } || (!id.isEmpty && (id == query || shortID == query))
    }

    static func parse(_ xml: Data) -> [AndroidNode] {
        let reader = Reader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        parser.parse()
        return reader.nodes
    }

    /// The elements worth naming, indented by nesting, each once.
    static func compact(_ nodes: [AndroidNode], limit: Int = 400) -> String {
        var seen = Set<String>()
        let lines = nodes.filter { !$0.text.isEmpty || !$0.label.isEmpty || !$0.id.isEmpty }.compactMap { node -> String? in
            let line = node.line
            return seen.insert(line).inserted ? String(repeating: "  ", count: min(node.depth, 12)) + line : nil
        }
        if lines.count > limit { return lines.prefix(limit).joined(separator: "\n") + "\n… \(lines.count - limit) more" }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 120 ? String(flat.prefix(120)) + "…" : flat
    }

    /// `[0,63][1080,210]`.
    static func bounds(_ text: String) -> (Int, Int, Int, Int)? {
        let numbers = text.split(whereSeparator: { "[],".contains($0) }).compactMap { Int($0) }
        return numbers.count == 4 ? (numbers[0], numbers[1], numbers[2], numbers[3]) : nil
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var nodes: [AndroidNode] = []
        private var depth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            guard name == "node" else { return }
            defer { depth += 1 }
            guard let bounds = attributes["bounds"].flatMap(AndroidNode.bounds) else { return }
            let kind = attributes["class"].flatMap { $0.split(separator: ".").last.map(String.init) } ?? "View"
            nodes.append(AndroidNode(kind: kind, text: attributes["text"] ?? "", label: attributes["content-desc"] ?? "", id: attributes["resource-id"] ?? "",
                                     bounds: bounds, enabled: attributes["enabled"] != "false", depth: depth))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "node" { depth -= 1 }
        }
    }
}

/// `input text` takes ASCII only; spaces become `%s`, and the whole goes in single quotes for the device's shell.
func androidInputText(_ text: String) throws -> String {
    guard text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 }) else {
        throw ToolFailure("Android's input types plain ASCII only, without line breaks; for other text, paste it or use the app's own way.")
    }
    let spaced = text.replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: " ", with: "%s")
    return "'" + spaced.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private let deviceProperty = ("device", "string", "The device: an emulator's name (AVD), a serial such as emulator-5554, or a model. The running one by default.")

func failure(_ result: ProcessOutput, _ fallback: String) -> ToolResult {
    let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return ToolResult(text.isEmpty ? fallback : clippedOutput(text), isError: true)
}

// MARK: Tools

struct AndroidDevicesTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_devices",
        description: "List the Android devices and emulators running, with their serial, and the emulators (AVDs) on this Mac that android_boot can start.",
        inputSchema: schema([], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let devices = try await sdk.devices()
        let avds = await sdk.avds()
        var lines = devices.map { "\($0.title) — \($0.state) — \($0.serial)" }
        if lines.isEmpty { lines.append("Nothing running.") }
        let idle = avds.filter { avd in !devices.contains { $0.avd == avd } }
        if !idle.isEmpty { lines.append("Emulators not running: " + idle.joined(separator: ", ")) }
        if sdk.emulator == nil { lines.append("The Android emulator isn't installed (Android Studio → SDK Manager → Android Emulator).") }
        return ToolResult(lines.joined(separator: "\n"))
    }
}

struct AndroidBootTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_boot",
        description: "Start an Android emulator (an AVD from android_devices) without a window and wait until it has booted. Gives its serial.",
        inputSchema: schema([("avd", "string", "The emulator's name, such as Medium_Phone_API_36.1.")], required: ["avd"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let avd = try arguments.string("avd")
        guard let emulator = sdk.emulator else { throw ToolFailure("The Android emulator isn't installed (Android Studio → SDK Manager → Android Emulator).") }
        let avds = await sdk.avds()
        guard avds.contains(avd) else { throw ToolFailure("No emulator named \(avd). Those here: \(avds.isEmpty ? "none" : avds.joined(separator: ", ")).") }
        if let running = try await sdk.devices().first(where: { $0.avd == avd && $0.state == "device" }) {
            return ToolResult("\(avd) is already running — \(running.serial).")
        }
        let before = Set(try await sdk.devices().map(\.serial))
        // Started on its own: it outlives the call, and its output goes nowhere.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: emulator)
        process.arguments = ["-avd", avd, "-no-window", "-no-audio", "-no-boot-anim"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = ContinuousClock.now + .seconds(300)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(2))
            guard process.isRunning else { return ToolResult("The emulator \(avd) stopped while starting (status \(process.terminationStatus)).", isError: true) }
            let devices = (try? await sdk.devices()) ?? []
            guard let new = devices.first(where: { !before.contains($0.serial) && $0.isEmulator }), new.state == "device" else { continue }
            let booted = try? await sdk.adb(["shell", "getprop", "sys.boot_completed"], serial: new.serial, timeout: .seconds(10))
            if booted?.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                return ToolResult("\(avd) is running, without a window — \(new.serial).")
            }
        }
        return ToolResult("\(avd) didn't finish booting in five minutes; it may still be starting (android_devices).", isError: true)
    }
}

struct AndroidShutdownTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_shutdown",
        description: "Shut down a running Android emulator.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        guard device.isEmulator else { throw ToolFailure("\(device.title) is a device, not an emulator; it isn't shut down from here.") }
        let result = try await sdk.adb(["emu", "kill"], serial: device.serial)
        guard result.status == 0 else { return failure(result, "Couldn’t shut down \(device.title).") }
        return ToolResult("Shut down \(device.title).")
    }
}

struct AndroidInstallTool: Tool {
    let sdk: AndroidSDK
    var fetch: (@Sendable (String) async throws -> URL)?

    var spec: ToolSpec {
        ToolSpec(
            name: "android_install",
            description: fetch == nil
                ? "Install an APK on this Mac (such as build/app/outputs/flutter-apk/app-debug.apk or app/build/outputs/apk/debug/app-debug.apk) on a running Android device or emulator, replacing the app if it's there."
                : "Install an APK built where the project is (such as build/app/outputs/flutter-apk/app-debug.apk or app/build/outputs/apk/debug/app-debug.apk) on a running Android device or emulator of this Mac's: it is brought here first. Replaces the app if it's there.",
            inputSchema: schema([("apk", "string", fetch == nil ? "Path to the .apk on this Mac." : "Path to the .apk where the project is."), deviceProperty], required: ["apk"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let given = try arguments.string("apk")
        guard given.hasSuffix(".apk") else { throw ToolFailure("\(given) isn't an .apk.") }
        // An APK android_build made in the copy here is taken where it is; others come from where the project is.
        let built = AndroidBuildTool.isBuiltHere(given)
        let apk = built ? URL(fileURLWithPath: given) : try await fetch?(given) ?? resolvePath(given)
        defer { if fetch != nil, !built { try? FileManager.default.removeItem(at: apk) } }
        guard FileManager.default.fileExists(atPath: apk.path(percentEncoded: false)) else {
            throw ToolFailure("No .apk at \(apk.path(percentEncoded: false)) on this Mac.")
        }
        let device = try await sdk.device(arguments.optionalString("device"))
        let result = try await sdk.adb(["install", "-r", apk.path(percentEncoded: false)], serial: device.serial, timeout: .seconds(600))
        guard result.status == 0, result.output.contains("Success") else { return failure(result, "Couldn’t install \(apk.lastPathComponent).") }
        return ToolResult("Installed \(apk.lastPathComponent) on \(device.title).")
    }
}

struct AndroidLaunchTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_launch",
        description: "Launch an installed app on a running Android device by its package name, stopping it first; or open a link (a URL or deep link) in what handles it.",
        inputSchema: schema([("package", "string", "Such as com.example.app."), ("url", "string", "A URL or deep link to open instead."), deviceProperty], required: []),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        if let url = arguments.optionalString("url") {
            let quoted = "'" + url.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let result = try await sdk.adb(["shell", "am start -a android.intent.action.VIEW -d \(quoted)"], serial: device.serial)
            guard result.status == 0, !result.output.contains("Error") else { return failure(result, "Couldn’t open \(url).") }
            return ToolResult("Opened \(url) on \(device.title).")
        }
        let package = try arguments.string("package")
        guard package.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }) else { throw ToolFailure("\(package) isn't a package name.") }
        _ = try await sdk.adb(["shell", "am", "force-stop", package], serial: device.serial)
        let result = try await sdk.adb(["shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"], serial: device.serial)
        guard result.status == 0, !result.output.contains("No activities found") else { return failure(result, "Couldn’t launch \(package); is it installed?") }
        return ToolResult("Launched \(package) on \(device.title).")
    }
}

struct AndroidScreenTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_screen",
        description: "Read a running Android device's screen: takes a screenshot, saves it as a PNG on this Mac, and gives it as a picture with the text on it, top to bottom.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        let file = FileManager.default.temporaryDirectory.appending(path: "android-\(device.serial)-\(Int(Date.now.timeIntervalSince1970)).png")
        let remote = "/sdcard/ai-studio-screen.png"
        let shot = try await sdk.adb(["shell", "screencap", "-p", remote], serial: device.serial)
        guard shot.status == 0 else { return failure(shot, "Couldn’t take a screenshot of \(device.title).") }
        let pull = try await sdk.adb(["pull", remote, file.path(percentEncoded: false)], serial: device.serial)
        guard pull.status == 0, let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return failure(pull, "The screenshot of \(device.title) couldn’t be read.")
        }
        let text = try await ScreenshotTool.recognizeText(in: image)
        return ToolResult("Screenshot of \(device.title) (\(image.width)×\(image.height)): \(file.path(percentEncoded: false))\n\n" + (text.isEmpty ? "No text on screen." : truncated(text)),
                          images: MessageAttachments.image(image).map { [$0] } ?? [])
    }
}

struct AndroidUITool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_ui",
        description: "Read a running Android device's screen as its UI tree: each element's kind, description, text, #resource-id, bounds and the point to tap, in pixels. Cheaper and more exact than a screenshot for finding what to tap.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        let nodes = try await sdk.hierarchy(device.serial)
        let text = AndroidNode.compact(nodes)
        return ToolResult(text.isEmpty ? "Nothing on \(device.title)'s screen has text, a description or an ID." : "\(device.title):\n\(text)")
    }
}

struct AndroidTapTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_tap",
        description: "Tap on a running Android device: at a point in pixels (as android_ui gives them), or on the element whose text, description or resource ID is given. long: true holds it.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "x": .object(["type": .string("number")]),
                "y": .object(["type": .string("number")]),
                "element": .object(["type": .string("string"), "description": .string("Text, description or resource ID of the element to tap.")]),
                "long": .object(["type": .string("boolean"), "description": .string("Hold for a long press.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        var point: (Int, Int)
        var what: String
        if let element = arguments.optionalString("element") {
            let nodes = try await sdk.hierarchy(device.serial)
            guard let node = nodes.first(where: { $0.matches(element) && $0.enabled }) ?? nodes.first(where: { $0.matches(element) }) else {
                throw ToolFailure("Nothing called \(element) on the screen; see android_ui.")
            }
            point = node.center
            what = node.line
        } else {
            guard let x = arguments["x"]?.intValue, let y = arguments["y"]?.intValue else { throw ToolFailure("Give x and y, or an element.") }
            point = (x, y)
            what = "\(point.0),\(point.1)"
        }
        let command = arguments["long"] == .bool(true)
            ? ["shell", "input", "swipe", "\(point.0)", "\(point.1)", "\(point.0)", "\(point.1)", "800"]
            : ["shell", "input", "tap", "\(point.0)", "\(point.1)"]
        let result = try await sdk.adb(command, serial: device.serial)
        guard result.status == 0 else { return failure(result, "Couldn’t tap \(what).") }
        return ToolResult("Tapped \(what).")
    }
}

struct AndroidTypeTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_type",
        description: "Type text into the focused field of a running Android device (plain ASCII); submit: true presses Enter after it.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "text": .object(["type": .string("string")]),
                "submit": .object(["type": .string("boolean"), "description": .string("Press Enter after it.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([.string("text")]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let text = try arguments.string("text")
        let quoted = try androidInputText(text)
        let device = try await sdk.device(arguments.optionalString("device"))
        let result = try await sdk.adb(["shell", "input text \(quoted)"], serial: device.serial)
        guard result.status == 0 else { return failure(result, "Couldn’t type.") }
        if arguments["submit"] == .bool(true) { _ = try await sdk.adb(["shell", "input", "keyevent", "66"], serial: device.serial) }
        return ToolResult("Typed \(text.count) characters\(arguments["submit"] == .bool(true) ? " and pressed Enter" : "").")
    }
}

struct AndroidSwipeTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_swipe",
        description: "Swipe on a running Android device: from one point to another in pixels, or in a direction (up scrolls the content down).",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "direction": .object(["type": .string("string"), "enum": .array(["up", "down", "left", "right"].map(JSONValue.string))]),
                "from_x": .object(["type": .string("number")]), "from_y": .object(["type": .string("number")]),
                "to_x": .object(["type": .string("number")]), "to_y": .object(["type": .string("number")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        let points: [Int]
        if let direction = arguments.optionalString("direction") {
            let (width, height) = try await sdk.screenSize(device.serial)
            let (cx, cy) = (width / 2, height / 2)
            points = switch direction {
            case "up": [cx, height * 7 / 10, cx, height * 3 / 10]
            case "down": [cx, height * 3 / 10, cx, height * 7 / 10]
            case "left": [width * 8 / 10, cy, width * 2 / 10, cy]
            case "right": [width * 2 / 10, cy, width * 8 / 10, cy]
            default: throw ToolFailure("The direction is up, down, left or right.")
            }
        } else {
            let values = ["from_x", "from_y", "to_x", "to_y"].compactMap { arguments[$0]?.intValue }
            guard values.count == 4 else { throw ToolFailure("Give a direction, or from_x, from_y, to_x and to_y.") }
            points = values
        }
        let result = try await sdk.adb(["shell", "input", "swipe"] + points.map(String.init) + ["300"], serial: device.serial)
        guard result.status == 0 else { return failure(result, "Couldn’t swipe.") }
        return ToolResult("Swiped from \(points[0]),\(points[1]) to \(points[2]),\(points[3]).")
    }
}

struct AndroidPressTool: Tool {
    let sdk: AndroidSDK
    static let keys: [String: Int] = ["home": 3, "back": 4, "enter": 66, "return": 66, "backspace": 67, "delete": 67, "tab": 61,
                                      "escape": 111, "recents": 187, "power": 26, "volume_up": 24, "volume_down": 25, "menu": 82]
    let spec = ToolSpec(
        name: "android_press",
        description: "Press a button or key on a running Android device: home, back, enter, backspace, tab, escape, recents, power, volume_up, volume_down, menu, or an Android key code.",
        inputSchema: schema([("key", "string", "The button or key."), deviceProperty], required: ["key"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let key = try arguments.string("key").lowercased()
        guard let code = Self.keys[key] ?? Int(key) else { throw ToolFailure("No key \(key). Known: \(Self.keys.keys.sorted().joined(separator: ", ")), or a key code.") }
        let device = try await sdk.device(arguments.optionalString("device"))
        let result = try await sdk.adb(["shell", "input", "keyevent", String(code)], serial: device.serial)
        guard result.status == 0 else { return failure(result, "Couldn’t press \(key).") }
        return ToolResult("Pressed \(key).")
    }
}

struct AndroidLogTool: Tool {
    let sdk: AndroidSDK
    let spec = ToolSpec(
        name: "android_logs",
        description: "Read a running Android device's recent log (logcat): the last lines, only an app's when its package is given, only warnings and errors if asked.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "package": .object(["type": .string("string"), "description": .string("Only this app's lines, while it runs.")]),
                "lines": .object(["type": .string("integer"), "description": .string("How many of the last lines; 300 by default.")]),
                "errors_only": .object(["type": .string("boolean"), "description": .string("Only warnings and errors.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([]),
        ]),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await sdk.device(arguments.optionalString("device"))
        var command = ["logcat", "-d", "-t", String(min(max(arguments.optionalInt("lines") ?? 300, 1), 5000))]
        if let package = arguments.optionalString("package") {
            let pid = try await sdk.adb(["shell", "pidof", "-s", package], serial: device.serial)
            let id = pid.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard pid.status == 0, Int(id) != nil else { return ToolResult("\(package) isn't running on \(device.title).", isError: true) }
            command += ["--pid", id]
        }
        if arguments["errors_only"] == .bool(true) { command.append("*:W") }
        let result = try await sdk.adb(command, serial: device.serial, timeout: .seconds(60), limit: 400_000)
        guard result.status == 0 else { return failure(result, "Couldn’t read the log.") }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(text.isEmpty ? "Nothing in the log." : clippedOutput(text))
    }
}
