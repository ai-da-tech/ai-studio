import AgentKit
import Foundation

/// Builds an Android app with its Gradle wrapper on this Mac — a native Android project, or a Flutter app's android
/// folder — with a JDK Gradle takes and the Mac's Android SDK; for a project in a sandbox or on an SSH host, from a
/// copy of the task's working copy here. Gives the APKs it made, and installs one when a device is named.
struct AndroidBuildTool: Tool {
    let sdk: AndroidSDK
    let place: XcodeTools

    var spec: ToolSpec {
        ToolSpec(
            name: "android_build",
            description: "Build an Android app with its Gradle wrapper (./gradlew) on this Mac, with the Mac's Android SDK and a JDK Gradle takes — a project in a sandbox or on an SSH host from a copy of the task's working copy here, uncommitted changes included. Gives the errors, or the APKs made, which android_install takes; with device, installs the first.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("The folder with gradlew, relative to the project's folder; the project's folder or its android folder by default.")]),
                    "task": .object(["type": .string("string"), "description": .string("The Gradle task: assembleDebug by default, such as :app:assembleRelease or bundleDebug.")]),
                    "device": .object(["type": .string("string"), "description": .string("Install the APK made on this running device or emulator (serial or name).")]),
                ]),
                "required": .array([]),
            ]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        var folder = try await place.resolve(arguments.optionalString("path"))
        if !Self.hasWrapper(folder), Self.hasWrapper(folder.appending(path: "android")) { folder = folder.appending(path: "android") }
        guard Self.hasWrapper(folder) else { throw ToolFailure("No Gradle wrapper (gradlew) in \(folder.path(percentEncoded: false)) or its android folder.") }
        let task = arguments.optionalString("task").flatMap { $0.isEmpty ? nil : $0 } ?? "assembleDebug"
        guard let javaHome = Self.javaHome() else {
            throw ToolFailure("No JDK for Gradle on this Mac: Android Studio's, or Homebrew's openjdk@21 or openjdk@17 (brew install openjdk@21).")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["JAVA_HOME"] = javaHome
        environment["PATH"] = "\(javaHome)/bin:" + ProcessRunner.toolPath
        if let root = sdk.root { environment["ANDROID_HOME"] = root; environment["ANDROID_SDK_ROOT"] = root }
        let started = Date()
        let result = try await ProcessRunner.run("/bin/sh", ["./gradlew", task, "--console=plain", "--warning-mode=summary"], in: folder,
                                                 environment: environment, timeout: .seconds(3600), limit: 400_000)
        if result.timedOut { return ToolResult("Gradle didn’t finish in time.\n" + clippedOutput(result.output), isError: true) }
        guard result.status == 0 else { return ToolResult("Gradle \(task) failed:\n" + Self.problems(result.output), isError: true) }
        let apks = Self.apks(in: folder, since: started.addingTimeInterval(-2))
        var lines = ["Built: gradle \(task) (JDK \((javaHome as NSString).lastPathComponent))."]
        lines += apks.map { "APK: \($0.path(percentEncoded: false))" }
        if apks.isEmpty { lines.append("It made no new APK.") }
        if let wanted = arguments.optionalString("device"), let apk = apks.first {
            let device = try await sdk.device(wanted)
            let installed = try await sdk.adb(["install", "-r", apk.path(percentEncoded: false)], serial: device.serial, timeout: .seconds(600))
            guard installed.status == 0, installed.output.contains("Success") else { return failure(installed, "Built, but couldn’t install \(apk.lastPathComponent).") }
            lines.append("Installed \(apk.lastPathComponent) on \(device.title).")
        }
        return ToolResult(lines.joined(separator: "\n"))
    }

    static func hasWrapper(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "gradlew").path(percentEncoded: false))
    }

    /// Whether a path is one android_build gave: in a copy of a project here, not where the project is.
    static func isBuiltHere(_ path: String) -> Bool {
        (path.contains("/.git/ai-studio-worktrees/build-") || path.contains("/AI Studio/BuildCopies/"))
            && FileManager.default.fileExists(atPath: path)
    }

    /// A JDK Gradle and the Android Gradle plugin take: `JAVA_HOME` if set, Android Studio's own, else Homebrew's 21
    /// or 17 — the newest Homebrew one may be newer than Gradle knows.
    static func javaHome(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        var candidates = [environment["JAVA_HOME"]].compactMap { $0 }
        candidates += ["/Applications/Android Studio.app/Contents/jbr/Contents/Home", "/Applications/Android Studio Preview.app/Contents/jbr/Contents/Home"]
        for version in ["21", "17"] {
            candidates += ["/opt/homebrew/opt/openjdk@\(version)/libexec/openjdk.jdk/Contents/Home", "/usr/local/opt/openjdk@\(version)/libexec/openjdk.jdk/Contents/Home"]
        }
        let folder = "/Library/Java/JavaVirtualMachines"
        let jdks = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        candidates += jdks.filter { $0.hasPrefix("microsoft-21") && $0.hasSuffix(".jdk") }
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            .map { folder + "/" + $0 + "/Contents/Home" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: "\($0)/bin/java") }
    }

    /// The APKs under the build's outputs written since `date`, newest first.
    static func apks(in folder: URL, since date: Date) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var found: [(URL, Date)] = []
        for case let url as URL in walker {
            let path = url.path(percentEncoded: false)
            if url.lastPathComponent == "node_modules" || url.lastPathComponent == ".gradle" { walker.skipDescendants(); continue }
            guard url.pathExtension == "apk", path.contains("/build/outputs/") else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified >= date { found.append((url, modified)) }
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// What of Gradle's output says why it failed: the errors, `What went wrong`, else the end.
    static func problems(_ output: String) -> String {
        let lines = output.split(separator: "\n").map(String.init)
        if let start = lines.firstIndex(where: { $0.contains("What went wrong") }) {
            let errors = lines.filter { $0.hasPrefix("e: ") || $0.contains(": error:") }.prefix(40)
            return (errors + lines[start...].prefix(30)).joined(separator: "\n")
        }
        return clippedOutput(output, limit: 6000)
    }
}
