import AgentKit
@testable import BuiltinTools
import Foundation
import Testing

@Suite struct XcodeToolsTests {
    let task = XcodeTools.TaskKey(id: "6F1C2A9B-0000-4000-8000-000000000001", title: "Fix the login screen")

    @Test func eachTaskBuildsApart() {
        #expect(task.short == "6F1C2A9B")
        #expect(XcodeTools.derivedData(for: task).path(percentEncoded: false).hasSuffix("AI Studio/DerivedData/task-6F1C2A9B/"))
        #expect(XcodeTools.derivedData(for: nil).lastPathComponent == "shared")
        #expect(XcodeTools.simulatorName(task) == "AI Studio 6F1C2A9B — Fix the login screen")
        #expect(XcodeTools.simulatorName(task).hasPrefix(XcodeTools.simulatorPrefix(task)))
    }

    @Test func theContainerIsFound() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xcode-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "App.xcodeproj"), withIntermediateDirectories: true)
        #expect(try XcodeContainer.find(at: folder).flags == ["-project", folder.appending(path: "App.xcodeproj").path(percentEncoded: false)])
        try FileManager.default.createDirectory(at: folder.appending(path: "App.xcworkspace"), withIntermediateDirectories: true)
        #expect(try XcodeContainer.find(at: folder).flags.first == "-workspace")
        let package = folder.appending(path: "Kit")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try XcodeContainer.find(at: package) }
        try Data("// swift-tools-version: 6.0".utf8).write(to: package.appending(path: "Package.swift"))
        #expect(try XcodeContainer.find(at: package) == XcodeContainer(folder: package, flags: []))
    }

    @Test func schemesAndProblems() {
        #expect(XcodeContainer.schemes(inList: Data(#"{"workspace":{"name":"Kit","schemes":["Kit","KitTests"]}}"#.utf8)) == ["Kit", "KitTests"])
        #expect(XcodeContainer.schemes(inList: Data(#"{"project":{"schemes":["App"],"targets":["App"]}}"#.utf8)) == ["App"])
        let output = """
            /p/A.swift:3:5: warning: unused variable 'x'
            /p/B.swift:9:1: error: cannot find 'y' in scope
            /p/B.swift:9:1: error: cannot find 'y' in scope
            ** BUILD FAILED **
            """
        #expect(buildProblems(output) == ["/p/B.swift:9:1: error: cannot find 'y' in scope", "** BUILD FAILED **", "/p/A.swift:3:5: warning: unused variable 'x'"])
    }

    @Test func destinations() {
        let watch = SimulatorDevice(udid: "W", name: "Apple Watch Ultra 3", runtime: "watchOS 26.2", state: "Booted")
        #expect(XcodeDestination.simulator(watch).destination == "platform=watchOS Simulator,id=W")
        #expect(XcodeDestination.simulator(watch).productsSuffix == "-watchsimulator")
        let phone = SimulatorDevice(udid: "P", name: "iPhone 17", runtime: "iOS 26.4", state: "Shutdown")
        #expect(XcodeDestination.simulator(phone).productsSuffix == "-iphonesimulator")
        let json = Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-4":[{"udid":"P","name":"iPhone 17","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}}"#.utf8)
        let parsed = try? SimulatorDevice.parse(json)
        #expect(parsed?.first?.deviceType == "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
        #expect(parsed?.first?.runtimeIdentifier == "com.apple.CoreSimulator.SimRuntime.iOS-26-4")
    }

    @Test func aProjectInASandboxIsBuiltFromItsCopyHere() async throws {
        let copy = FileManager.default.temporaryDirectory.appending(path: "xcode-copy-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: copy.appending(path: "Packages/Kit"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        let made = copy.path(percentEncoded: false)
        let tools = XcodeTools(task: task, root: nil, copy: XcodeTools.MacCopy(of: "/Users/me/app") { made })
        let base = URL(fileURLWithPath: made, isDirectory: true).path(percentEncoded: false)
        #expect(try await tools.resolve(nil).path(percentEncoded: false) == base)
        #expect(try await tools.resolve("/Users/me/app").path(percentEncoded: false) == base)
        #expect(try await tools.resolve("Packages/Kit").path(percentEncoded: false).hasSuffix("/Packages/Kit"))
        #expect(try await tools.resolve("/Users/me/app/Packages/Kit").path(percentEncoded: false).hasSuffix("/Packages/Kit"))
        // The Mac's own folder at the same path, or anything outside the copy, isn't built instead.
        await #expect(throws: (any Error).self) { try await tools.resolve("/Users/me/other") }
        await #expect(throws: (any Error).self) { try await tools.resolve("../outside") }
    }

    @Test func aPackagesOwnSchemeIsTakenNotADependencys() {
        let folder = URL(fileURLWithPath: "/x/Packages/StudioKit")
        #expect(XcodeContainer.packageScheme(in: ["AgentKit", "StudioKit-Package", "TextStory-Package"], folder: folder) == "StudioKit-Package")
        #expect(XcodeContainer.packageScheme(in: ["A", "B-Package"], folder: URL(fileURLWithPath: "/x/repo")) == "B-Package")
        #expect(XcodeContainer.packageScheme(in: ["A", "B-Package", "C-Package"], folder: URL(fileURLWithPath: "/x/repo")) == nil)
        #expect(XcodeContainer.packageScheme(in: ["Only"], folder: folder) == nil)
    }

    @Test func aPackageForTheMacAloneIsBuiltForTheMac() {
        #expect(XcodeContainer.isMacOnly(manifest: "let package = Package(name: \"K\", platforms: [.macOS(.v26)], products: [])"))
        #expect(!XcodeContainer.isMacOnly(manifest: "platforms: [.macOS(.v15), .iOS(.v18)],"))
        #expect(!XcodeContainer.isMacOnly(manifest: "let package = Package(name: \"K\")"))
    }

    @Test func aProjectElsewhereNeedsAPath() async throws {
        let tools = XcodeTools(task: task, root: nil)
        await #expect(throws: (any Error).self) { try await tools.resolve(nil) }
    }

    /// Builds and tests a small package for the Mac through the tools, into the task's own DerivedData, and makes
    /// the task a simulator and deletes it. With `STUDIO_SIMULATOR_LIVE=1`; needs Xcode.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SIMULATOR_LIVE"] == "1"))
    func aTaskBuildsTestsAndHasItsSimulator() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xcode-live-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = XcodeTools.TaskKey(id: "LIVE\(UUID().uuidString.prefix(4))", title: "Live check")
        defer { try? FileManager.default.removeItem(at: XcodeTools.derivedData(for: task)) }
        try FileManager.default.createDirectory(at: folder.appending(path: "Sources/Kit"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: "Tests/KitTests"), withIntermediateDirectories: true)
        try Data("""
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", platforms: [.macOS(.v15)], targets: [.target(name: "Kit"), .testTarget(name: "KitTests", dependencies: ["Kit"])])
            """.utf8).write(to: folder.appending(path: "Package.swift"))
        try Data("public func twice(_ x: Int) -> Int { x * 2 }\n".utf8).write(to: folder.appending(path: "Sources/Kit/Kit.swift"))
        try Data("import Testing\nimport Kit\n@Test func doubles() { #expect(twice(2) == 4) }\n".utf8).write(to: folder.appending(path: "Tests/KitTests/KitTests.swift"))

        let tools = XcodeTools(task: task, root: folder.path(percentEncoded: false))
        let build = try await XcodeBuildTool(tools: tools, testing: false).call(.object(["destination": .string("mac")]))
        #expect(!build.isError, "\(build.content)")
        #expect(FileManager.default.fileExists(atPath: XcodeTools.derivedData(for: task).appending(path: "Build/Products/Debug").path(percentEncoded: false)))
        let test = try await XcodeBuildTool(tools: tools, testing: true).call(.object(["destination": .string("mac")]))
        #expect(!test.isError, "\(test.content)")

        let simulator = TaskSimulatorTool(task: task)
        let made = try await simulator.call(.object([:]))
        #expect(!made.isError && made.content.contains("AI Studio \(task.short)"), "\(made.content)")
        let removed = try await simulator.call(.object(["remove": .bool(true)]))
        #expect(removed.content.hasPrefix("Deleted"), "\(removed.content)")
        #expect(try await Simctl.devices().allSatisfy { !$0.name.hasPrefix(XcodeTools.simulatorPrefix(task)) })
    }
}
