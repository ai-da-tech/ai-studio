@testable import BuiltinTools
import Testing

@Suite struct AndroidDisplayTests {
    @Test func cameraOverrideIsExplicit() {
        #expect(AndroidDisplay.launchArguments("Pixel", camera: .configured) == ["-avd", "Pixel", "-no-window"])
        #expect(AndroidDisplay.launchArguments("Pixel", camera: .webcam0) == ["-avd", "Pixel", "-no-window", "-camera-back", "webcam0"])
    }

    @Test func restrictEmulatorConsole() throws {
        let phone = AndroidDisplay(id: "phone", name: "USB", virtual: false)
        let emulator = AndroidDisplay(id: "emulator-5554", name: "Pixel", virtual: true)
        #expect(throws: ToolFailure.self) { try phone.arguments(.stop) }
        #expect(throws: ToolFailure.self) { try phone.arguments(.gps(1, 2)) }
        #expect(throws: ToolFailure.self) { try phone.arguments(.rotate(1)) }
        #expect(throws: ToolFailure.self) { try emulator.arguments(.gps(91, 0)) }
        #expect(throws: ToolFailure.self) { try emulator.arguments(.gps(0, .nan)) }
        #expect(try emulator.arguments(.gps(51, -1)) == ["emu", "geo", "fix", "-1.0", "51.0"])
        #expect(try emulator.arguments(.stop) == ["emu", "kill"])
        #expect(try emulator.arguments(.rotate(nil)) == ["shell", "wm", "user-rotation", "free"])
        #expect(try phone.arguments(.tap(30, 40)) == ["shell", "input", "tap", "30", "40"])
        #expect(throws: ToolFailure.self) { try phone.arguments(.type("x\ny")) }
    }
}

extension AndroidDisplayTests {
    @Test func selectionTracksAVDAcrossPowerChanges() {
        let offline = AndroidChoice.choices([], available: ["Pixel_8", "Pixel_9"])
        let selected = offline[1].id
        let phone = AndroidDisplay(id: "Pixel_9", name: "Pixel_9", virtual: false)
        let emulator = AndroidDisplay(id: "emulator-5554", name: "Pixel_9", virtual: true)
        let live = AndroidChoice.choices([phone, emulator], available: ["Pixel_8", "Pixel_9"])
        #expect(live.count == 3)
        #expect(AndroidChoice.selection("", in: live) == live[0].id)
        #expect(AndroidChoice.selection(selected, in: live) == selected)
        #expect(live.first { $0.id == selected }?.online == emulator)
        #expect(AndroidChoice.selection(selected, in: offline) == selected)
        #expect(AndroidChoice.selection("missing", in: offline) == offline[0].id)
        #expect(AndroidChoice.selection(selected, in: []) == "")
    }
}
