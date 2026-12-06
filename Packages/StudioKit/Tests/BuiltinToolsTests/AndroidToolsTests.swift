import AgentKit
@testable import BuiltinTools
import Foundation
import Testing

@Suite struct AndroidToolsTests {
    @Test func theSDKIsFound() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "android-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: home) }
        let tools = home.appending(path: "Library/Android/sdk/platform-tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tools.appending(path: "adb").path(percentEncoded: false), contents: Data(), attributes: [.posixPermissions: 0o755])
        let sdk = AndroidSDK.find(environment: [:], home: home.path(percentEncoded: false))
        #expect(sdk?.adb == tools.appending(path: "adb").path(percentEncoded: false))
        #expect(sdk?.emulator == nil)
    }

    @Test func devicesAndScreens() {
        let devices = AndroidDevice.parse("""
            List of devices attached
            emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
            R58M123ABC             unauthorized usb:1-1 transport_id:2

            """)
        #expect(devices.map(\.serial) == ["emulator-5554", "R58M123ABC"])
        #expect(devices[0].isEmulator && devices[0].model == "sdk_gphone64_arm64" && devices[0].title == "sdk gphone64 arm64")
        #expect(devices[1].state == "unauthorized" && !devices[1].isEmulator)
        #expect(AndroidSDK.size(inWM: "Physical size: 1080x2400\n")! == (1080, 2400))
        #expect(AndroidSDK.size(inWM: "Physical size: 1080x2400\nOverride size: 720x1600\n")! == (720, 1600))
    }

    @Test func theUITreeIsMadeShort() {
        let xml = Data("""
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
            <node index="0" text="" resource-id="" class="android.widget.FrameLayout" content-desc="" enabled="true" bounds="[0,0][1080,2400]">
              <node index="0" text="Sign in" resource-id="com.example:id/login" class="android.widget.Button" content-desc="" enabled="true" bounds="[100,200][500,300]" />
              <node index="1" text="" resource-id="" class="android.widget.ImageButton" content-desc="Back" enabled="false" bounds="[0,63][147,210]" />
            </node></hierarchy>
            """.utf8)
        let nodes = AndroidNode.parse(xml)
        #expect(nodes.count == 3)
        #expect(nodes[1].center == (300, 250) && nodes[1].matches("login") && nodes[1].matches("sign in") && nodes[1].matches("com.example:id/login"))
        #expect(AndroidNode.compact(nodes) == """
              Button = “Sign in” #login [100,200 400×100] tap 300,250
              ImageButton “Back” (disabled) [0,63 147×147] tap 73,136
            """)
    }

    @Test func typedTextIsQuoted() throws {
        #expect(try androidInputText("hello world") == "'hello%sworld'")
        #expect(try androidInputText("it's 100%") == "'it'\\''s%s100\\%'")
        #expect(throws: (any Error).self) { try androidInputText("привет") }
        #expect(throws: (any Error).self) { try androidInputText("two\nlines") }
    }

    /// Starts an emulator of this Mac without a window, opens Settings, reads its UI tree, taps, swipes, reads the
    /// screen and the log, goes home and shuts the emulator down — only if it started it. With
    /// `STUDIO_ANDROID_LIVE=<AVD name>`; needs the Android SDK.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ANDROID_LIVE"] != nil))
    func anAgentDrivesAnEmulator() async throws {
        let avd = ProcessInfo.processInfo.environment["STUDIO_ANDROID_LIVE"]!
        let sdk = try #require(AndroidSDK.find())
        let wasRunning = try await sdk.devices().contains { $0.avd == avd }
        let boot = try await AndroidBootTool(sdk: sdk).call(.object(["avd": .string(avd)]))
        #expect(!boot.isError, "\(boot.content)")
        let device = JSONValue.string(avd)

        let launch = try await AndroidLaunchTool(sdk: sdk).call(.object(["package": .string("com.android.settings"), "device": device]))
        #expect(!launch.isError, "\(launch.content)")
        try await Task.sleep(for: .seconds(3))
        let ui = try await AndroidUITool(sdk: sdk).call(.object(["device": device]))
        #expect(ui.content.contains("tap "), "\(ui.content)")
        let swipe = try await AndroidSwipeTool(sdk: sdk).call(.object(["direction": .string("up"), "device": device]))
        #expect(!swipe.isError, "\(swipe.content)")
        let screen = try await AndroidScreenTool(sdk: sdk).call(.object(["device": device]))
        #expect(screen.content.hasPrefix("Screenshot of"), "\(screen.content)")
        let log = try await AndroidLogTool(sdk: sdk).call(.object(["package": .string("com.android.settings"), "lines": .number(20), "device": device]))
        #expect(!log.isError, "\(log.content)")
        let home = try await AndroidPressTool(sdk: sdk).call(.object(["key": .string("home"), "device": device]))
        #expect(!home.isError, "\(home.content)")
        if !wasRunning {
            let off = try await AndroidShutdownTool(sdk: sdk).call(.object(["device": device]))
            #expect(!off.isError, "\(off.content)")
        }
    }
}
