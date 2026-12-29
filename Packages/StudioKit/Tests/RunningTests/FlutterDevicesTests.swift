import Foundation
import Testing
@testable import Running

@Suite struct FlutterDevicesTests {
    @Test func launchMatchesPlatformAndHostWithoutGuessing() {
        let target = FlutterDevices.Emulator(id: "Pixel", name: "Pixel", platform: "android")
        func device(_ id: String, _ platform: String = "android-arm64", virtual: Bool = true) -> FlutterDevices.Device {
            .init(id: id, name: id, platform: platform, isEmulator: virtual)
        }
        let others = [device("ios", "ios"), device(FlutterMacDevice.named("remote")),
                      device("phone", virtual: false), device("old")]
        let previous: Set<String> = ["old"]
        #expect(target.launchedDevice(in: others, excluding: previous) == nil)
        #expect(target.launchedDevice(in: others + [device("new")], excluding: previous)?.id == "new")
        #expect(target.launchedDevice(in: [device("a"), device("b")], excluding: previous) == nil)
    }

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

@Suite struct MoreEntryPointTests {
    @Test func swiftMainsAndTests() {
        let xc = "import XCTest\n\nfinal class CartTests: XCTestCase {\n    func testTotal() {\n    }\n    func helper() {}\n}\n"
        #expect(EntryPoints.find(fileName: "CartTests.swift", text: xc).map(\.name) == ["CartTests/testTotal"])
        let testing = "import Testing\n\n@Test func adds() {}\n\n@Test(\"subtracts\")\nfunc subtracts() async throws {}\n"
        #expect(EntryPoints.find(fileName: "MathTests.swift", text: testing).map(\.name) == ["adds", "subtracts"])
        #expect(EntryPoints.find(fileName: "App.swift", text: "@main\nstruct App {}\n").map(\.kind) == [.main])
        #expect(EntryPoints.find(fileName: "main.swift", text: "import Foundation\n\nprint(1)\n").map(\.line) == [3])
        #expect(EntryPoints.find(fileName: "Package.swift", text: "@main\n").isEmpty)
    }

    @Test func pytestTestsByTheirIDs() {
        let text = "import pytest\n\ndef test_top():\n    pass\n\nclass TestCart:\n    def test_total(self):\n        pass\n    def helper(self):\n        pass\n\ndef helper():\n    pass\n"
        #expect(EntryPoints.find(fileName: "test_cart.py", text: text).map(\.name) == ["test_top", "TestCart::test_total"])
        #expect(EntryPoints.find(fileName: "cart.py", text: text).isEmpty)
    }

    @Test func javaScriptFilesRunUnderNode() throws {
        let entry = try #require(EntryPoints.find(fileName: "tool.ts", text: "import fs from 'node:fs';\n\nconsole.log(1);\n").first)
        #expect(entry.line == 3 && entry.language == .javascript)
        #expect(entry.runConfiguration(folder: "/w", file: "tool.ts")?.command == "node 'tool.ts'")
        // A test file runs whole, and each named test by itself.
        #expect(EntryPoints.find(fileName: "tool.test.ts", text: "test('adds', () => {})\n").map(\.name) == ["main", "adds"])
        #expect(EntryPoints.find(fileName: "types.d.ts", text: "declare const x: number\n").isEmpty)
    }
}

@Suite struct CSharpEntryPointTests {
    @Test func mainsTopLevelStatementsAndTests() {
        let classic = "namespace App;\n\npublic static class Program\n{\n    public static async Task<int> Main(string[] args)\n    {\n        return 0;\n    }\n}\n"
        #expect(EntryPoints.find(fileName: "Program.cs", text: classic).map(\.line) == [5])
        let topLevel = "using System;\n\nvar name = \"ann\";\nConsole.WriteLine(name);\n"
        #expect(EntryPoints.find(fileName: "Program.cs", text: topLevel).map(\.line) == [3])
        let tests = "public class CartTests\n{\n    [Fact]\n    public void Totals()\n    {\n    }\n\n    [Theory]\n    [InlineData(1)]\n    public async Task Adds(int x)\n    {\n    }\n\n    public void Helper() {}\n}\n"
        #expect(EntryPoints.find(fileName: "CartTests.cs", text: tests).map(\.name) == ["CartTests.Totals", "CartTests.Adds"])
    }

    @Test func anAppWithoutAChosenDeviceGoesToOneItIsMadeFor() {
        let mac = FlutterDevices.Device(id: "macos", name: "macOS", platform: "darwin", isEmulator: false)
        let chrome = FlutterDevices.Device(id: "chrome", name: "Chrome", platform: "web-javascript", isEmulator: false)
        let phone = FlutterDevices.Device(id: "68CC86E3", name: "iPhone 17 Pro", platform: "ios", isEmulator: true)
        // A phone app: the booted simulator, not this Mac or the browser it isn't made for.
        #expect(FlutterDevices.preferred(among: [mac, chrome, phone], appFolders: ["lib", "ios", "android"])?.id == "68CC86E3")
        #expect(FlutterDevices.preferred(among: [mac, chrome], appFolders: ["lib", "ios", "android"]) == nil)
        #expect(FlutterDevices.preferred(among: [chrome, phone, mac], appFolders: ["ios", "macos", "web"])?.id == "macos")
        #expect(FlutterDevices.preferred(among: [mac, chrome], appFolders: ["web"])?.id == "chrome")
    }
}
