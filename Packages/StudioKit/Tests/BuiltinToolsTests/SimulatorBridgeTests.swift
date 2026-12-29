@testable import BuiltinTools
import Foundation
import Testing

@Suite struct SimulatorBridgeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_BRIDGE_DEVICE"] != nil))
    func livePreview() async throws {
        let device = try #require(ProcessInfo.processInfo.environment["STUDIO_BRIDGE_DEVICE"])
        let bridge = try await SimulatorBridge.pair(device: device, bundle: "tech.ai-da.StudioBridgeTest")
        defer { bridge.clear() }
        let event = #"{"identifier":"00000000-0000-0000-0000-000000000001","name":"Studio fixture","rssi":-42,"services":["180D"]}"#
        for _ in 0..<20 {
            try bridge.publish(Data(event.utf8), as: .bluetooth)
            try await Task.sleep(for: .seconds(1))
        }
    }

    @Test func subscriptionIdentifiers() {
        let id = UUID().uuidString
        #expect(SimulatorSensors.Subscription(device: id, service: "180D", characteristic: "2A37") != nil)
        #expect(SimulatorSensors.Subscription(device: id, service: "ZZZZ", characteristic: "2A37") == nil)
        #expect(SimulatorSensors.Subscription(device: "", service: "180D", characteristic: "2A37") == nil)
        #expect(SimulatorSensors.Subscription(device: id, service: "180D", characteristic: "123") == nil)
    }

    @Test func sessionIsolation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = root.appendingPathComponent(".studio-request")
        #expect(throws: CocoaError.self) { try SimulatorBridge(root: root) }
        try Data(UUID().uuidString.utf8).write(to: request)
        let bridge = try SimulatorBridge(root: root)
        for kind in SimulatorBridge.Sample.allCases {
            try bridge.publish(Data([1, 2]), as: kind)
            #expect(try Data(contentsOf: bridge.file(kind)) == Data([1, 2]))
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: request.path)
        #expect(!bridge.connected)
        try Data(UUID().uuidString.utf8).write(to: request)
        #expect(throws: CocoaError.self) { try bridge.publish(Data(), as: .jpeg) }
        bridge.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [".studio-request"])
    }
}
