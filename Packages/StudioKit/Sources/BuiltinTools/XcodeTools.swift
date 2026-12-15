import AgentKit
import Foundation

/// Builds and tests Xcode projects and Swift packages on this Mac, for a task: each task builds into a DerivedData
/// of its own and can have a simulator of its own, so two tasks building the same app don't overwrite each other's
/// products or fight over a simulator. Building runs the project's own build scripts, so both go through the gate.
public struct XcodeTools: Sendable {
    /// The task the tools build for: its DerivedData and simulator are named after it.
    public struct TaskKey: Sendable, Equatable {
        public let id: String
        public let title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }

        /// What names the task's things: the start of its identifier, letters and digits only.
        var short: String { String(id.filter { $0.isLetter || $0.isNumber }.prefix(8)) }
    }

    /// A copy on this Mac of the task's folder elsewhere — a sandbox or a container — made or brought up to date
    /// before each build, so what is built is the agent's own working copy as it is.
    public struct MacCopy: Sendable {
        /// The task's folder where the project is, as its agent names it.
        public let folder: String
        /// Brings the copy up to date and gives its path on this Mac.
        public let make: @Sendable () async throws -> String

        public init(of folder: String, make: @escaping @Sendable () async throws -> String) {
            self.folder = folder
            self.make = make
        }
    }

    let task: TaskKey?
    /// The project's main folder, where relative paths start; nil when the project isn't on this Mac.
    let root: URL?
    let copy: MacCopy?

    public init(task: TaskKey?, root: String?, copy: MacCopy? = nil) {
        self.task = task
        self.root = root.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil }
        self.copy = copy
    }

    public var all: [any Tool] {
        [XcodeBuildTool(tools: self, testing: false), XcodeBuildTool(tools: self, testing: true), TaskSimulatorTool(task: task),
         XcodeRunTool(tools: self), MacAppOutputTool(), MacAppStopTool()]
    }

    /// Where the task's builds go: AI Studio's own folder, one DerivedData per task.
    public static func derivedData(for task: TaskKey?) -> URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/DerivedData/\(task.map { "task-\($0.short)" } ?? "shared")", directoryHint: .isDirectory)
    }

    /// The name of the task's own simulator; found again by its start.
    static func simulatorPrefix(_ task: TaskKey) -> String { "AI Studio \(task.short)" }

    static func simulatorName(_ task: TaskKey) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? simulatorPrefix(task) : "\(simulatorPrefix(task)) — \(title.prefix(32))"
    }

    /// The folder or file to build: on the task's copy here when the project is elsewhere — a path relative to the
    /// project, or one inside its folder there — else on the project's folder or as given.
    func resolve(_ path: String?) async throws -> URL {
        if let copy {
            let base = URL(fileURLWithPath: try await copy.make(), isDirectory: true)
            var relative = path ?? ""
            let folder = copy.folder.hasSuffix("/") ? String(copy.folder.dropLast()) : copy.folder
            if relative == folder { relative = "" } else if relative.hasPrefix(folder + "/") { relative = String(relative.dropFirst(folder.count + 1)) }
            guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else {
                throw ToolFailure("The project isn't on this Mac: give a path inside its folder \(folder), or relative to it; it is built from a copy of the task's working copy on this Mac.")
            }
            let url = relative.isEmpty ? base : base.appending(path: relative).standardizedFileURL
            guard url.path(percentEncoded: false).hasPrefix(base.path(percentEncoded: false)),
                  FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw ToolFailure("Nothing at \(relative) in the task's working copy.")
            }
            return url
        }
        guard let path, !path.isEmpty else {
            guard let root else { throw ToolFailure("The project isn't on this Mac, so Xcode can't build it here. Give the path of a copy on this Mac.") }
            return root
        }
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") || root == nil ? resolvePath(path) : root!.appending(path: expanded).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw ToolFailure("Nothing at \(url.path(percentEncoded: false)) on this Mac.")
        }
        return url
    }
}

/// What `xcodebuild` is given to find the project: a workspace, a project, or a folder with either or a
/// Package.swift, where it finds the package itself.
struct XcodeContainer: Equatable {
    let folder: URL
    let flags: [String]

    static func find(at url: URL) throws -> XcodeContainer {
        switch url.pathExtension {
        case "xcworkspace": return XcodeContainer(folder: url.deletingLastPathComponent(), flags: ["-workspace", url.path(percentEncoded: false)])
        case "xcodeproj": return XcodeContainer(folder: url.deletingLastPathComponent(), flags: ["-project", url.path(percentEncoded: false)])
        default: break
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
        if let workspace = names.first(where: { $0.hasSuffix(".xcworkspace") }) {
            return XcodeContainer(folder: url, flags: ["-workspace", url.appending(path: workspace).path(percentEncoded: false)])
        }
        if let project = names.first(where: { $0.hasSuffix(".xcodeproj") }) {
            return XcodeContainer(folder: url, flags: ["-project", url.appending(path: project).path(percentEncoded: false)])
        }
        if names.contains("Package.swift") { return XcodeContainer(folder: url, flags: []) }
        throw ToolFailure("No Xcode workspace, project or Package.swift in \(url.path(percentEncoded: false)).")
    }

    /// A Swift package whose platforms are the Mac's alone: built and tested on the Mac, not a simulator.
    var isMacOnlyPackage: Bool {
        guard flags.isEmpty, let manifest = try? String(contentsOf: folder.appending(path: "Package.swift"), encoding: .utf8) else { return false }
        return Self.isMacOnly(manifest: manifest)
    }

    static func isMacOnly(manifest: String) -> Bool { SwiftPackages.isMacOnly(manifest: manifest) }

    /// The scheme of all of a package's products, `<Name>-Package` — the package's own, not a dependency's, which
    /// are listed too: the one named as the folder, else the one the folder's name starts with, else the only one.
    static func packageScheme(in schemes: [String], folder: URL) -> String? {
        guard schemes.count > 1 else { return nil }
        let packages = schemes.filter { $0.hasSuffix("-Package") }
        let name = folder.lastPathComponent.lowercased()
        return packages.first { $0.lowercased() == name + "-package" }
            ?? packages.first { name.hasPrefix($0.dropLast("-Package".count).lowercased()) }
            ?? (packages.count == 1 ? packages[0] : nil)
    }

    /// The schemes `xcodebuild -list -json` names.
    static func schemes(inList json: Data) -> [String] {
        guard let list = try? JSONValue(json: json) else { return [] }
        let schemes = list["workspace"]?["schemes"] ?? list["project"]?["schemes"]
        return (schemes?.arrayValue ?? []).compactMap(\.stringValue)
    }
}

/// Where a build is for, and where its products land under Build/Products.
struct XcodeDestination: Equatable {
    let destination: String
    /// The products folder's suffix: `-iphonesimulator`, `-iphoneos`, or none for the Mac.
    let productsSuffix: String
    let simulator: SimulatorDevice?

    /// `iOS 26.4` → the simulator platform and its products' suffix.
    static func simulator(_ device: SimulatorDevice) -> XcodeDestination {
        let platform = device.runtime.split(separator: " ").first.map(String.init) ?? "iOS"
        let (name, sdk) = switch platform {
        case "watchOS": ("watchOS Simulator", "watchsimulator")
        case "tvOS": ("tvOS Simulator", "appletvsimulator")
        case "xrOS", "visionOS": ("visionOS Simulator", "xrsimulator")
        default: ("iOS Simulator", "iphonesimulator")
        }
        return XcodeDestination(destination: "platform=\(name),id=\(device.udid)", productsSuffix: "-\(sdk)", simulator: device)
    }

    static let anySimulator = XcodeDestination(destination: "generic/platform=iOS Simulator", productsSuffix: "-iphonesimulator", simulator: nil)
    static let device = XcodeDestination(destination: "generic/platform=iOS", productsSuffix: "-iphoneos", simulator: nil)
    static let mac = XcodeDestination(destination: "platform=macOS", productsSuffix: "", simulator: nil)
}

/// The lines of `xcodebuild -quiet` worth a model's reading: errors first, then warnings, each once.
func buildProblems(_ output: String, limit: Int = 60) -> [String] {
    var seen = Set<String>()
    // xcodebuild's own odd line for a step that succeeded quietly isn't a problem.
    let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.contains("failed with exit code 0 ") }
    let errors = lines.filter { $0.contains("error:") || $0.contains("** BUILD FAILED **") || $0.contains("** TEST FAILED **") || $0.contains(" failed (") }
    let warnings = lines.filter { $0.contains("warning:") }
    return (errors + warnings).filter { seen.insert($0).inserted }.prefix(limit).map { $0 }
}

struct XcodeBuildTool: Tool {
    let tools: XcodeTools
    let testing: Bool

    var spec: ToolSpec {
        ToolSpec(
            name: testing ? "xcode_test" : "xcode_build",
            description: testing
                ? "Run an Xcode scheme's tests on this Mac (xcodebuild test) on a simulator or the Mac, in this task's own DerivedData. Gives the failures, or that they passed."
                : "Build an Xcode workspace, project or Swift package on this Mac (xcodebuild) into this task's own DerivedData, for a simulator (the task's own if it has one), a device or the Mac. Gives the errors and warnings and, when built, the .app to install with simulator_install or device_install.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("The folder, .xcworkspace or .xcodeproj; relative to the project's folder, which is the default. A project in a sandbox or on an SSH host is built from a copy of the task's working copy on this Mac, uncommitted changes included.")]),
                    "scheme": .object(["type": .string("string"), "description": .string("The scheme; needed only when there are several.")]),
                    "destination": .object(["type": .string("string"), "description": .string("\"simulator\" (the default, except for a package for the Mac alone: the task's simulator, else the running one, else any iOS simulator), a simulator's name or UDID, \"device\" (any iOS device, signed) or \"mac\".")]),
                    "configuration": .object(["type": .string("string"), "description": .string("Debug (the default) or Release.")]),
                    "only_testing": .object(["type": .string("string"), "description": .string("For tests: run only this target, class or test, such as MyAppTests/LoginTests.")]),
                ]),
                "required": .array([]),
            ]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await build(arguments).result
    }

    /// Builds or tests as asked; with the scheme built and where its products went.
    func build(_ arguments: JSONValue, forcing forced: String? = nil) async throws -> (result: ToolResult, scheme: String, products: URL) {
        let container = try XcodeContainer.find(at: try await tools.resolve(arguments.optionalString("path")))
        let scheme = try await scheme(arguments.optionalString("scheme"), in: container)
        let destination = try await destination(forced ?? arguments.optionalString("destination") ?? (container.isMacOnlyPackage ? "mac" : nil))
        if testing, destination == .device { throw ToolFailure("Tests run on a simulator or the Mac here.") }
        let configuration = arguments.optionalString("configuration") ?? "Debug"
        let derivedData = XcodeTools.derivedData(for: tools.task)
        var command = container.flags + ["-scheme", scheme, "-configuration", configuration, "-destination", destination.destination,
                                         "-derivedDataPath", derivedData.path(percentEncoded: false), "-quiet",
                                         // As Xcode's own build after the user trusts them: the build is approved
                                         // already, and runs the project's scripts anyway.
                                         "-skipPackagePluginValidation", "-skipMacroValidation"]
        if testing, let only = arguments.optionalString("only_testing") { command += ["-only-testing:\(only)"] }
        command.append(testing ? "test" : "build")
        let result = try await ProcessRunner.run("/usr/bin/xcrun", ["xcodebuild"] + command, in: container.folder, timeout: .seconds(testing ? 3600 : 1800), limit: 400_000)
        let target = destination.simulator.map { "\($0.name) (\($0.runtime))" } ?? destination.destination
        let products = derivedData.appending(path: "Build/Products/\(configuration)\(destination.productsSuffix)")
        if result.timedOut { return (ToolResult("xcodebuild didn’t finish in time.\n" + clippedOutput(result.output), isError: true), scheme, products) }
        let problems = buildProblems(result.output)
        guard result.status == 0 else {
            let body = problems.isEmpty ? clippedOutput(result.output) : problems.joined(separator: "\n")
            return (ToolResult("\(testing ? "Tests of" : "Building") \(scheme) for \(target) failed:\n\(body)", isError: true), scheme, products)
        }
        var lines = [testing ? "\(scheme)'s tests passed on \(target)." : "Built \(scheme) (\(configuration)) for \(target)."]
        if !problems.isEmpty { lines.append("Warnings:\n" + problems.joined(separator: "\n")) }
        if !testing {
            let apps = ((try? FileManager.default.contentsOfDirectory(atPath: products.path(percentEncoded: false))) ?? []).filter { $0.hasSuffix(".app") }.sorted()
            for app in apps {
                let url = products.appending(path: app)
                lines.append("App: \(url.path(percentEncoded: false))" + (Bundle(url: url)?.bundleIdentifier.map { " — bundle ID \($0)" } ?? ""))
            }
        }
        return (ToolResult(lines.joined(separator: "\n")), scheme, products)
    }

    private func scheme(_ wanted: String?, in container: XcodeContainer) async throws -> String {
        if let wanted { return wanted }
        let list = try await ProcessRunner.run("/usr/bin/xcrun", ["xcodebuild", "-list", "-json"] + container.flags, in: container.folder, timeout: .seconds(180))
        // The JSON follows whatever xcodebuild says first about resolving packages.
        let output = list.output
        let start = output.hasPrefix("{") ? output.startIndex : output.range(of: "\n{").map { output.index(after: $0.lowerBound) }
        let json = start.map { Data(output[$0...].utf8) } ?? Data()
        let schemes = XcodeContainer.schemes(inList: json)
        // A package of several products: the scheme of all of them, which builds and tests everything.
        if container.flags.isEmpty, let all = XcodeContainer.packageScheme(in: schemes, folder: container.folder) { return all }
        guard schemes.count == 1 else {
            throw ToolFailure(schemes.isEmpty ? "No schemes found: \(clippedOutput(list.output, limit: 4000))" : "Which scheme? There are: \(schemes.joined(separator: ", ")).")
        }
        return schemes[0]
    }

    private func destination(_ wanted: String?) async throws -> XcodeDestination {
        switch wanted?.lowercased() {
        case "device": return .device
        case "mac", "macos": return .mac
        case nil, "simulator":
            let devices = try await Simctl.devices()
            if let task = tools.task, let own = devices.first(where: { $0.name.hasPrefix(XcodeTools.simulatorPrefix(task)) }) { return .simulator(own) }
            return devices.first(where: \.isBooted).map(XcodeDestination.simulator) ?? .anySimulator
        case .some:
            guard let device = SimulatorDevice.find(wanted!, in: try await Simctl.devices()) else {
                throw ToolFailure("No simulator named \(wanted!); see simulators.")
            }
            return .simulator(device)
        }
    }
}

/// The task's own simulator: made the first time like a simulator already here, started without a window, and
/// removed when the task no longer needs it.
struct TaskSimulatorTool: Tool {
    let task: XcodeTools.TaskKey?

    let spec = ToolSpec(
        name: "simulator_for_task",
        description: "Give this task a simulator of its own, so its runs don't disturb other tasks': made the first time as a copy of a kind already here (a new device of the same model and OS), then started without a window. xcode_build and xcode_test use it by default. remove: true deletes it once the task is done.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "like": .object(["type": .string("string"), "description": .string("The model and OS to make it as: a simulator's name such as \"iPhone 17 Pro\" or \"iPhone 17 Pro (iOS 26.2)\". The newest iPhone by default.")]),
                "remove": .object(["type": .string("boolean"), "description": .string("Delete the task's simulator instead.")]),
            ]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let task else { throw ToolFailure("There's no task to make a simulator for here.") }
        let devices = try await Simctl.devices()
        let own = devices.first { $0.name.hasPrefix(XcodeTools.simulatorPrefix(task)) }
        if arguments["remove"] == .bool(true) {
            guard let own else { return ToolResult("This task has no simulator of its own.") }
            if own.isBooted { _ = try await Simctl.run(["shutdown", own.udid]) }
            let result = try await Simctl.run(["delete", own.udid])
            guard result.status == 0 else { return Simctl.failure(result, "Couldn’t delete \(own.name).") }
            return ToolResult("Deleted \(own.name).")
        }
        let device: SimulatorDevice
        if let own {
            device = own
        } else {
            let model: SimulatorDevice? = if let like = arguments.optionalString("like") {
                SimulatorDevice.find(like, in: devices)
            } else {
                devices.first { $0.name.hasPrefix("iPhone") && !$0.deviceType.isEmpty }
            }
            guard let model, !model.deviceType.isEmpty, !model.runtimeIdentifier.isEmpty else {
                throw ToolFailure("No simulator to make it like; see simulators.")
            }
            let name = XcodeTools.simulatorName(task)
            let created = try await Simctl.run(["create", name, model.deviceType, model.runtimeIdentifier], timeout: .seconds(120))
            let udid = created.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard created.status == 0, !udid.isEmpty else { return Simctl.failure(created, "Couldn’t make a simulator like \(model.name).") }
            device = SimulatorDevice(udid: udid, name: name, runtime: model.runtime, state: "Shutdown",
                                     runtimeIdentifier: model.runtimeIdentifier, deviceType: model.deviceType)
        }
        if !device.isBooted {
            let boot = try await Simctl.run(["boot", device.udid], timeout: .seconds(120))
            guard boot.status == 0 else { return Simctl.failure(boot, "Made \(device.name) but couldn’t start it.") }
            _ = try? await Simctl.run(["bootstatus", device.udid], timeout: .seconds(240))
        }
        return ToolResult("\(device.name) (\(device.runtime)) is running, without a window — \(device.udid). It's this task's: xcode_build and xcode_test use it, and the simulator tools take its name.")
    }
}

/// What a Swift package's manifest says that matters to where it builds.
public enum SwiftPackages {
    /// Its platforms are the Mac's alone: it needs the Mac's frameworks, so it builds, runs and debugs on a Mac.
    public static func isMacOnly(manifest: String) -> Bool {
        guard let platforms = manifest.range(of: "platforms:") else { return false }
        let list = manifest[platforms.upperBound...].prefix { $0 != "]" }
        return list.contains(".macOS") && !["iOS", "tvOS", "watchOS", "visionOS", "macCatalyst"].contains { list.contains(".\($0)") }
    }
}
