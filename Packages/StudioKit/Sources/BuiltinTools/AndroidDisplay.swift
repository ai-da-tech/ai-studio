import Foundation

/// User-driven controls for the editor. Every adb operation addresses one explicit serial.
public struct AndroidDisplay: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let virtual: Bool

    public static func list() async throws -> ([Self], [String]) {
        guard let sdk = AndroidSDK.find() else { throw ToolFailure(String(localized: "Android SDK not found.")) }
        let online = try await sdk.devices().filter { $0.state == "device" }
        let names = Set(online.compactMap(\.avd))
        let available = await sdk.avds().filter { !names.contains($0) }
        return (online.map { Self(id: $0.serial, name: $0.title, virtual: $0.isEmulator) }, available)
    }

    public enum Camera: String, CaseIterable, Sendable {
        case configured, webcam0, emulated, none
    }

    static func launchArguments(_ avd: String, camera: Camera) -> [String] {
        ["-avd", avd, "-no-window"] + (camera == .configured ? [] : ["-camera-back", camera.rawValue])
    }

    public static func start(_ avd: String, camera: Camera) async throws -> Self {
        guard let sdk = AndroidSDK.find(), let emulator = sdk.emulator, await sdk.avds().contains(avd) else {
            throw ToolFailure(String(localized: "Android emulator not found."))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: emulator)
        process.arguments = launchArguments(avd, camera: camera)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = ContinuousClock.now + .seconds(180)
        while ContinuousClock.now < deadline, process.isRunning {
            try await Task.sleep(for: .seconds(2))
            if let device = try await sdk.devices().first(where: { $0.avd == avd && $0.state == "device" }),
               try await sdk.adb(["shell", "getprop", "sys.boot_completed"], serial: device.serial)
                .output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                return Self(id: device.serial, name: avd, virtual: true)
            }
        }
        throw ToolFailure(String(localized: "Emulator not ready. Refresh the device list."))
    }

    public enum Action: Sendable {
        case tap(Int, Int), swipe(Int, Int, Int, Int), type(String), home, enter, rotate(Int?), gps(Double, Double), stop
    }

    func arguments(_ action: Action) throws -> [String] {
        switch action {
        case let .tap(x, y): return ["shell", "input", "tap", String(x), String(y)]
        case let .swipe(x, y, a, b): return ["shell", "input", "swipe", String(x), String(y), String(a), String(b), "300"]
        case let .type(text): return ["shell", "input text \(try androidInputText(text))"]
        case .home: return ["shell", "input", "keyevent", "KEYCODE_HOME"]
        case .enter: return ["shell", "input", "keyevent", "KEYCODE_ENTER"]
        case .rotate(nil) where virtual: return ["shell", "wm", "user-rotation", "free"]
        case let .rotate(angle?) where virtual && (0...3).contains(angle):
            return ["shell", "wm", "user-rotation", "lock", String(angle)]
        case let .gps(lat, lon) where virtual && (-90...90).contains(lat) && (-180...180).contains(lon):
            return ["emu", "geo", "fix", String(lon), String(lat)]
        case .stop where virtual && id.hasPrefix("emulator-"): return ["emu", "kill"]
        default: throw ToolFailure(String(localized: "Invalid emulator action."))
        }
    }

    public func send(_ action: Action) async throws {
        _ = try await command(arguments(action))
    }

    private func command(_ args: [String], limit: Int = 4096) async throws -> String {
        guard !id.isEmpty, let sdk = AndroidSDK.find() else { throw ToolFailure(String(localized: "Android SDK not found.")) }
        let result = try await sdk.adb(args, serial: id, timeout: .seconds(12), limit: limit)
        guard result.status == 0, !result.timedOut, !result.output.hasPrefix("KO:") else {
            throw ToolFailure(String(result.output.prefix(300)))
        }
        return result.output
    }

    public func capture() async throws -> Data {
        let encoded = try await command(["shell", "screencap -p | base64"], limit: 24_000_000)
        guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw ToolFailure(String(localized: "Couldn’t read the Android screen."))
        }
        return data
    }
}

/// An AVD keeps its identity across launches even when adb assigns a new serial.
public struct AndroidChoice: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let online: AndroidDisplay?

    public static func choices(_ devices: [AndroidDisplay], available: [String]) -> [Self] {
        var seen = Set<String>()
        var result = devices.map { device in
            let key = "avd:" + device.name
            let useName = device.virtual && seen.insert(key).inserted
            return Self(id: useName ? key : "adb:" + device.id, name: device.name, online: device)
        }
        for name in available where seen.insert("avd:" + name).inserted {
            result.append(Self(id: "avd:" + name, name: name, online: nil))
        }
        return result
    }

    public static func selection(_ current: String, in choices: [Self]) -> String {
        choices.first { $0.id == current }?.id ?? choices.first?.id ?? ""
    }
}
