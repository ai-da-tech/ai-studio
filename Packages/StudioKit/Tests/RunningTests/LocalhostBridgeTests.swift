@testable import Running
import Testing

@Suite struct LocalhostBridgeTests {
    @Test func portsAreThoseLocalhostNamesWithAPort() {
        let texts = [
            "--dart-define=API_BASE_URL=http://localhost:8080",
            "--dart-define=WS=ws://127.0.0.1:8080/chat",
            "http://[::1]:5050/auth.html and LOCALHOST:3000",
            "http://localhost/ has none, nor https://taina.app:443 or http://mylocalhost:9000 or 10.0.2.2:8080",
        ]
        #expect(LocalhostBridge.ports(in: texts) == [8080, 5050, 3000])
    }

    @Test func adbsOnlineDevicesAreItsSerials() {
        let output = """
        List of devices attached
        emulator-5554\tdevice
        R58M12ABCDE\tunauthorized
        192.168.1.20:5555\tdevice

        """
        #expect(AndroidReverse.online(in: output) == ["emulator-5554", "192.168.1.20:5555"])
    }

    @Test func aRunsDeviceIsTheChosenOneOrItsCommands() {
        let chosen = RunConfiguration(name: "app", source: .flutter, steps: [.init(command: "flutter run -d chrome", folder: "/w", environment: [FlutterDevices.deviceVariable: "emulator-5554"])])
        #expect(chosen.device == "emulator-5554")
        let named = RunConfiguration(name: "app", source: .vscode, steps: [.init(command: "cd app && flutter run --device-id='iPhone 17' --flavor dev", folder: "/w")])
        #expect(named.device == "iPhone 17")
        let short = RunConfiguration(name: "app", source: .vscode, steps: [.init(command: "flutter run -d emulator-5554 --dart-define=API_BASE_URL=http://localhost:8080", folder: "/w")])
        #expect(short.device == "emulator-5554")
        #expect(LocalhostBridge.ports(in: short.texts) == [8080])
        #expect(RunConfiguration(name: "go", source: .go, steps: [.init(command: "go run ./cmd/server", folder: "/w")]).device == nil)
    }
}
