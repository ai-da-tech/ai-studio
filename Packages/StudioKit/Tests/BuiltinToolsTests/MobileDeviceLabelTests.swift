@testable import BuiltinTools
import Testing

@Suite struct MobileDeviceLabelTests {
    @Test func taskSimulator() {
        let name = "AI Studio 6A917808 — Проанализируй проект"
        let type = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
        #expect(MobileDeviceLabel.simulator(name: name, type: type, runtime: "iOS 27") == "iPhone 17 Pro · iOS 27")
        #expect(MobileDeviceLabel.simulator(name: name, type: "", runtime: "iOS 27") == "iOS 27")
        #expect(MobileDeviceLabel.simulator(name: "QA", type: type, runtime: "iOS 27") == "QA · iOS 27")
    }

    @Test func matchingModels() {
        let titles = ["b": "Pixel 9", "a": "Pixel 9", "c": "Pixel 8"]
        #expect(MobileDeviceLabel.android("Pixel_9_API_36") == "Pixel 9 API 36")
        #expect(MobileDeviceLabel.unique("Pixel 9", id: "b", titles: titles) == "Pixel 9 · #2")
        #expect(MobileDeviceLabel.unique("Pixel 8", id: "c", titles: titles) == "Pixel 8")
    }
}
