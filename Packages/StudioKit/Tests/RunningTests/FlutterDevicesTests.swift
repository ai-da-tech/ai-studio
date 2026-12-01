import Foundation
import Testing
@testable import Running

@Suite struct FlutterDevicesTests {
    @Test func devicesAndEmulatorsAreReadFromFlutter() {
        let devices = FlutterDevices.parseDevices("""
        Waiting for devices…
        [{"name": "macOS", "id": "macos", "isSupported": true, "targetPlatform": "darwin", "emulator": false},
         {"name": "iPhone 17 Pro", "id": "68CC86E3", "isSupported": true, "targetPlatform": "ios", "emulator": true},
         {"name": "Old", "id": "old", "isSupported": false, "targetPlatform": "android-arm", "emulator": false}]
        """)
        #expect(devices.map(\.id) == ["macos", "68CC86E3"])
        #expect(devices[1].isEmulator && devices[1].symbol == "iphone" && devices[0].symbol == "desktopcomputer")

        let emulators = FlutterDevices.parseEmulators("""
        2 available emulators:

        Id                    • Name                  • Manufacturer • Platform

        apple_ios_simulator   • iOS Simulator         • Apple        • ios
        Medium_Phone_API_36.1 • Medium Phone API 36.1 • Generic      • android
        """)
        #expect(emulators.map(\.id) == ["apple_ios_simulator", "Medium_Phone_API_36.1"])
        #expect(emulators.map(\.platform) == ["ios", "android"])
    }

    @Test func aChosenDeviceReachesTheRunCommands() throws {
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .dart)
        let run = try #require(entry.runConfiguration(folder: "/app/lib", file: "main.dart")).setting([FlutterDevices.deviceVariable: "68CC86E3"])
        #expect(run.steps.allSatisfy { $0.environment[FlutterDevices.deviceVariable] == "68CC86E3" })
        #expect(run.command.contains("${STUDIO_FLUTTER_DEVICE:-}"))
    }

    /// The script picks the chosen device over the desktop, in a real shell.
    @Test func theScriptTakesTheChosenDevice() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "flutter-device-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "lib"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: "macos"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "name: app\ndependencies:\n  flutter:\n    sdk: flutter\n".write(to: folder.appending(path: "pubspec.yaml"), atomically: true, encoding: .utf8)
        let script = EntryPoint.fromDartPackage("main.dart", flutter: "echo flutter $device", dart: "echo dart")
        func run(_ environment: String) throws -> String {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", environment + script]
            process.currentDirectoryURL = folder.appending(path: "lib")
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(try run("") == "flutter -d macos")
        #expect(try run("STUDIO_FLUTTER_DEVICE=68CC86E3; ") == "flutter -d 68CC86E3")
    }
}
