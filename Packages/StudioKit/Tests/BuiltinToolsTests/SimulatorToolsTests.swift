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

    @Test func pairedDevicesWithoutSimulators() throws {
        let json = Data("""
            {"info":{},"result":{"devices":[
              {"identifier":"4F97FE30","deviceProperties":{"bootState":"booted","name":"My Watch","osVersionNumber":"27.0"},
               "hardwareProperties":{"deviceType":"appleWatch","platform":"watchOS","productType":"Watch7,2"},
               "connectionProperties":{"pairingState":"paired","transportType":"localNetwork","tunnelState":"disconnected"}},
              {"identifier":"63472F0D","deviceProperties":{"name":"iPhone 17"},"hardwareProperties":{"reality":"simulated","platform":"iOS"}},
              {"identifier":"A1B2","deviceProperties":{"name":"My iPhone","osVersionNumber":"26.5"},
               "hardwareProperties":{"marketingName":"iPhone 17 Pro","platform":"iOS","reality":"physical"},
               "connectionProperties":{"pairingState":"paired","transportType":"wired","tunnelState":"connected"}}]}}
            """.utf8)
        let devices = try PairedDevice.parse(json)
        #expect(devices.map(\.name) == ["My Watch", "My iPhone"])
        #expect(!devices[0].isReachable && devices[1].isReachable)
        #expect(devices[0].line == "My Watch — Watch7,2, watchOS 27.0 — localNetwork, paired, tunnel disconnected — 4F97FE30")
        #expect(devices[1].line.hasPrefix("My iPhone — iPhone 17 Pro, iOS 26.5"))
    }

    @Test func framesComeWhole() {
        var reader = FrameReader()
        let first = Data([0, 0, 0, 3, 1, 2, 3])
        let second = Data([0, 0, 0, 2, 9, 8])
        let stream = first + second
        #expect(reader.append(stream.prefix(5)).isEmpty)
        #expect(reader.append(stream.dropFirst(5).prefix(4)) == [Data([1, 2, 3])])
        #expect(reader.append(stream.dropFirst(9)) == [Data([9, 8])])
        #expect(reader.append(Data()).isEmpty)
    }

    @Test func theTreeIsMadeShort() throws {
        let json = Data("""
            [{"type":"Application","AXLabel":"Safari","frame":{"x":0,"y":0,"width":402,"height":874},"children":[
              {"type":"Group","AXLabel":null,"frame":{"x":0,"y":0,"width":402,"height":874},"children":[
                {"type":"Button","AXLabel":"Back","AXUniqueId":"BackButton","frame":{"x":34,"y":792,"width":48,"height":48},"enabled":true,"children":[]},
                {"type":"TextField","AXLabel":"Address","AXValue":"\\u200eexample.com","AXUniqueId":"TabBarItemTitle?x=1","frame":{"x":136,"y":806,"width":104,"height":20.3},"children":[]},
                {"type":"Button","AXLabel":"Back","AXUniqueId":"BackButton","frame":{"x":34,"y":792,"width":48,"height":48},"enabled":true,"children":[]},
                {"type":"Button","AXLabel":"Go","frame":{"x":0,"y":0,"width":10,"height":10},"enabled":false,"children":[]}]}]}]
            """.utf8)
        #expect(UITree.compact(json) == """
            Application “Safari” [0,0 402×874] tap 201,437
              Button “Back” #BackButton [34,792 48×48] tap 58,816
              TextField “Address” = “example.com” #TabBarItemTitle [136,806 104×20] tap 188,816
              Button “Go” (disabled) [0,0 10×10] tap 5,5
            """)
        let displays = Data(#"{"command":"displays","data":{"result":{"activeScreen":{"height":874,"width":402,"scale":3}}}}"#.utf8)
        #expect(try SimulatorSwipeTool.size(inDisplays: displays) == (402, 874))
    }

    /// With AXe: `STUDIO_SIMULATOR_LIVE=<simulator> STUDIO_AXE=<path to axe>`. Safari's address field read from the
    /// tree, tapped, a page typed into it, and the tree read again.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SIMULATOR_LIVE"] != nil && ProcessInfo.processInfo.environment["STUDIO_AXE"] != nil),
          .timeLimit(.minutes(6)))
    func anAgentTapsAndTypes() async throws {
        let environment = ProcessInfo.processInfo.environment
        let device = JSONValue.string(environment["STUDIO_SIMULATOR_LIVE"]!)
        let tools = Dictionary(uniqueKeysWithValues: SimulatorTools(axe: URL(filePath: environment["STUDIO_AXE"]!)).all.map { ($0.spec.name, $0) })
        #expect(!(try await tools["simulator_boot"]!.call(.object(["device": device]))).isError)
        _ = try await tools["simulator_open_url"]!.call(.object(["device": device, "url": .string("https://example.com")]))
        var tree = ""
        for _ in 0..<10 where !tree.contains("#TabBarItemTitle") {
            try await Task.sleep(for: .seconds(2))
            tree = try await tools["simulator_ui"]!.call(.object(["device": device])).content
        }
        #expect(tree.contains("TextField “Address”"), "\(tree)")
        // The first tap may only close a tip Safari shows over the page, as an agent would see in the tree.
        for _ in 0..<3 where !tree.contains("#URL") {
            let tap = try await tools["simulator_tap"]!.call(.object(["device": device, "id": .string("TabBarItemTitle")]))
            #expect(!tap.isError, "\(tap.content)")
            try await Task.sleep(for: .seconds(1))
            tree = try await tools["simulator_ui"]!.call(.object(["device": device])).content
        }
        #expect(tree.contains("#URL"), "\(tree)")
        let typed = try await tools["simulator_type"]!.call(.object(["device": device, "text": .string("example.org"), "submit": .bool(true)]))
        #expect(!typed.isError, "\(typed.content)")
        var after = ""
        for _ in 0..<10 where !after.contains("example.org") {
            try await Task.sleep(for: .seconds(2))
            after = try await tools["simulator_ui"]!.call(.object(["device": device])).content
        }
        #expect(after.contains("example.org"), "\(after)")
        let swipe = try await tools["simulator_swipe"]!.call(.object(["device": device, "direction": .string("up")]))
        #expect(!swipe.isError, "\(swipe.content)")
        let home = try await tools["simulator_press"]!.call(.object(["device": device, "button": .string("home")]))
        #expect(!home.isError, "\(home.content)")
        _ = try await tools["simulator_shutdown"]!.call(.object(["device": device]))
    }
}
