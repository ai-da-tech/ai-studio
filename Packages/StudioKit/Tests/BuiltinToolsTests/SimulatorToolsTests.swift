import AgentKit
import Foundation
import Testing
@testable import BuiltinTools

@Suite struct SimulatorToolsTests {
    private let list = Data("""
    {"devices": {
      "com.apple.CoreSimulator.SimRuntime.iOS-26-2": [
        {"udid": "A1", "name": "iPhone 17 Pro", "state": "Shutdown", "isAvailable": true},
        {"udid": "A2", "name": "iPad Air 11-inch (M3)", "state": "Shutdown", "isAvailable": true}
      ],
      "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
        {"udid": "B1", "name": "iPhone 17 Pro", "state": "Shutdown", "isAvailable": true},
        {"udid": "B2", "name": "iPhone Air", "state": "Booted", "isAvailable": true},
        {"udid": "B3", "name": "Broken", "state": "Shutdown", "isAvailable": false}
      ]
    }}
    """.utf8)

    @Test func devicesNewestRuntimeFirst() throws {
        let devices = try SimulatorDevice.parse(list)
        #expect(devices.map(\.udid) == ["B1", "B2", "A2", "A1"])
        #expect(devices[0].runtime == "iOS 26.4")
        #expect(devices[1].line == "iPhone Air (iOS 26.4) — Booted — B2")
    }

    @Test func findsByNameRuntimeUDIDOrBooted() throws {
        let devices = try SimulatorDevice.parse(list)
        #expect(SimulatorDevice.find("iPhone 17 Pro", in: devices)?.udid == "B1")
        #expect(SimulatorDevice.find("iphone 17 pro (iOS 26.2)", in: devices)?.udid == "A1")
        #expect(SimulatorDevice.find("a2", in: devices)?.udid == "A2")
        #expect(SimulatorDevice.find("booted", in: devices)?.udid == "B2")
        #expect(SimulatorDevice.find("iPad Air 11-inch (M3)", in: devices)?.udid == "A2")
        #expect(SimulatorDevice.find("Broken", in: devices) == nil)
    }

    @Test func onlyLookingIsFree() {
        let risks = Dictionary(uniqueKeysWithValues: SimulatorTools().all.map { ($0.spec.name, $0.spec.risk) })
        #expect(risks["simulators"] == .read && risks["simulator_screen"] == .read)
        #expect(["simulator_boot", "simulator_install", "simulator_launch", "simulator_open_url", "simulator_shutdown"].allSatisfy { risks[$0] == .write })
    }

    /// Starts a real simulator without a window, opens a web page in it (it needs the network), reads its screen and shuts it down:
    /// `STUDIO_SIMULATOR_LIVE="iPhone 17 Pro (iOS 26.2)"`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SIMULATOR_LIVE"] != nil), .timeLimit(.minutes(6)))
    func aSimulatorStartsShowsAPageAndStops() async throws {
        let device = JSONValue.string(ProcessInfo.processInfo.environment["STUDIO_SIMULATOR_LIVE"]!)
        let tools = Dictionary(uniqueKeysWithValues: SimulatorTools().all.map { ($0.spec.name, $0) })
        let boot = try await tools["simulator_boot"]!.call(.object(["device": device]))
        #expect(!boot.isError, "\(boot.content)")
        let listed = try await tools["simulators"]!.call(.object([:]))
        #expect(listed.content.split(separator: "\n").first?.contains("Booted") == true, "\(listed.content)")
        let page = "https://example.com"
        let opened = try await tools["simulator_open_url"]!.call(.object(["device": device, "url": .string(page)]))
        #expect(!opened.isError, "\(opened.content)")
        var screen = ""
        for _ in 0..<10 where !screen.contains("documentation") {
            try await Task.sleep(for: .seconds(3))
            screen = try await tools["simulator_screen"]!.call(.object(["device": device])).content
        }
        let stopped = try await tools["simulator_shutdown"]!.call(.object(["device": device]))
        #expect(screen.contains("documentation"), "\(screen)")
        #expect(!stopped.isError, "\(stopped.content)")
    }
}
