import AgentKit
@testable import Debugging
import Foundation
import Testing

@Suite struct BrowserBridgeTests {
    static func flutter(_ fields: [String: JSONValue]) -> DebugConfiguration {
        var all: [String: JSONValue] = ["type": .string("dart"), "request": .string("launch"), "program": .string("lib/main.dart")]
        all.merge(fields) { $1 }
        return DebugConfiguration(name: "app", type: "dart", request: "launch", arguments: .object(all), workspace: "/p")
    }

    @Test func vsCodesDeviceAndModeBecomeFlutterRunsArguments() {
        let configuration = Self.flutter(["deviceId": .string("chrome"), "flutterMode": .string("profile"), "args": .array([.string("--web-port=8200")])])
            .forFlutterAdapter()
        #expect(configuration.arguments["toolArgs"]?.arrayValue?.compactMap(\.stringValue) == ["-d", "chrome", "--profile"])
        #expect(configuration.arguments["deviceId"] == nil)
        #expect(configuration.arguments["args"]?.arrayValue?.count == 1)
        // A device the tool arguments already name stays theirs.
        let named = Self.flutter(["deviceId": .string("macos"), "toolArgs": .array([.string("-d"), .string("ios")])]).forFlutterAdapter()
        #expect(named.arguments["toolArgs"]?.arrayValue?.compactMap(\.stringValue) == ["-d", "ios"])
        let plain = Self.flutter([:])
        #expect(plain.forFlutterAdapter().arguments == plain.arguments)
    }

    @Test func chromeInASandboxGoesThroughTheBridge() {
        #expect(BrowserBridge.mode(for: Self.flutter(["deviceId": .string("chrome")])) == .macChrome)
        #expect(BrowserBridge.mode(for: Self.flutter(["deviceId": .string(BrowserBridge.insideChromiumDevice)])) == .inside(chromium: BrowserBridge.kitChromium))
        #expect(BrowserBridge.mode(for: Self.flutter(["deviceId": .string("linux")])) == nil)
        let bridged = Self.flutter(["deviceId": .string(BrowserBridge.macChromeDevice)]).throughBridge(chrome: "/home/a/chrome-1").forFlutterAdapter()
        #expect(bridged.arguments["toolArgs"]?.arrayValue?.compactMap(\.stringValue) == ["-d", "chrome"])
        #expect(bridged.arguments["env"]?["CHROME_EXECUTABLE"]?.stringValue == "/home/a/chrome-1")
    }

    @Test func chromesArgumentsForThisMac() {
        let arguments = ["--user-data-dir=/tmp/flutter_tools.x/chrome", "--remote-debugging-port=41231", "--disable-extensions", "http://localhost:8200"]
        let ports = BrowserBridge.ports(in: arguments)
        #expect(ports.debug == 41231)
        #expect(ports.pages == [8200])
        #expect(BrowserBridge.macArguments(arguments, profile: "/tmp/p") == ["--remote-debugging-port=41231", "--disable-extensions", "http://localhost:8200", "--user-data-dir=/tmp/p"])
    }
}
