import Foundation
import Testing
@testable import BuiltinTools

struct AppInspectionTests {
    @Test func systemApp() async throws {
        let report = try await AppInspection.inspect(URL(filePath: "/System/Applications/Calculator.app"))
        #expect(report.binary.contains("Mach-O"))
        #expect(report.signing.contains("Identifier="))
        #expect(report.signatureCheck == .passed)
        #expect(report.sourceName == "Calculator.app" && report.scope == "staticMetadata" && report.limitations == [])
        let legacy = #"{"executable":"e","binary":"b","signing":"s","libraries":"l"}"#
        #expect(try JSONDecoder().decode(AppInspection.self, from: Data(legacy.utf8)).limitations == nil)
        #expect(report.libraries.contains("/usr/lib/"))
        #expect(MacAppTools.all.contains { $0.spec.name == "app_inspect" })
    }

    @Test func nestedSignatureCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appending(path: "Contents/Helpers/Child.app")
        for app in [root, helper] {
            let folder = app.appending(path: "Contents/MacOS")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Demo",
                "CFBundleIdentifier": "test." + app.deletingPathExtension().lastPathComponent,
                "CFBundlePackageType": "APPL", "CFBundleVersion": "1"], format: .xml, options: 0)
            try plist.write(to: app.appending(path: "Contents/Info.plist"))
            try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: folder.appending(path: "Demo"))
        }
        for app in [helper, root] {
            let signed = try await ProcessRunner.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            try #require(signed.status == 0, "\(signed.output)")
        }
        let valid = try await AppInspection.inspect(root)
        #expect(valid.signatureCheck == .passed)
        try Data("changed".utf8).write(to: helper.appending(path: "Contents/Info.plist"))
        let changed = try await AppInspection.inspect(root)
        #expect(changed.signatureCheck == .failed)
        #expect(changed.signatureDiagnostics != nil)
    }

    @Test func rejectsLooseExecutable() async {
        await #expect(throws: ToolFailure.self) {
            _ = try await AppInspection.inspect(URL(filePath: "/bin/ls"))
        }
    }
}

extension AppInspectionTests {
    @Test func samplesCurrentProcess() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let sample = try await AppRuntime.sample(pid: pid)
        #expect(sample.pid == pid)
        #expect(sample.scope == "liveProcess" && sample.limitations == ["pointInTimeSample"])
        #expect(sample.parentPID == getppid())
        #expect(!sample.elapsed.isEmpty)
        #expect(sample.cpuPercent >= 0)
        #expect(sample.residentBytes > 0)
        #expect(MacAppTools.all.contains { $0.spec.name == "app_usage" })
    }

    @Test func rejectsInvalidProcess() async {
        await #expect(throws: ToolFailure.self) {
            _ = try await AppRuntime.sample(pid: -1)
        }
    }
}

extension AppInspectionTests {
    @Test func embeddedMacBundles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ data: Data) throws {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Demo",
            "CFBundleIdentifier": "test.helper", "NSCameraUsageDescription": "Scan"], format: .binary, options: 0)
        try write("Contents/Info.plist", plist)
        try write("Contents/MacOS/Demo", Data())
        try write("Contents/XPCServices/A.xpc/Contents/Info.plist", plist)
        try write("Contents/Library/LoginItems/B.app/Contents/Info.plist", plist)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Contents/Link.app"), withDestinationURL: root)
        let report = try AppBundleReport.inspect(root)
        let rows = try #require(report.helperDeclarations)
        #expect(rows.count == 2)
        #expect(rows.first?.hasPrefix("Contents/Library/LoginItems/B.app/") == true)
        #expect(rows.last?.contains("test.helper") == true)
        #expect(rows.last?.contains("Scan") == true)
        #expect(report.declarationsIncomplete == nil)
        let decoded = try JSONDecoder().decode(AppBundleReport.self, from: JSONEncoder().encode(report))
        #expect(decoded.helperDeclarations == rows)
        #expect(decoded.scope == "staticMetadata" && decoded.limitations == [])
        try write("Contents/PlugIns/C.appex/Contents/Info.plist", Data("broken".utf8))
        let partial = try AppBundleReport.inspect(root)
        #expect(partial.declarationsIncomplete == true)
        #expect(partial.limitations == ["partialReport"])
        #expect(partial.helperDeclarations == rows)
    }

    @Test func macDeclarations() throws {
        let result = AppBundleReport.declarationRows([
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["studio"]]],
            "NSCameraUsageDescription": "Scan",
            "NSAppTransportSecurity": ["NSAllowsArbitraryLoads": false],
            "CFBundleDocumentTypes": Data(), "Unrelated": "omit",
            "NSMicrophoneUsageDescription": String(repeating: "a", count: 1_048_576)
        ])
        #expect(result.incomplete)
        #expect(result.rows.count == 3)
        #expect(result.rows.first?.contains("studio") == true)
        #expect(result.rows.last?.contains("Scan") == true)
        let legacy = Data(#"{"frameworks":[],"plugins":[],"services":[],"manifests":[]}"#.utf8)
        let decoded = try JSONDecoder().decode(AppBundleReport.self, from: legacy)
        #expect(decoded.declarations == nil)
    }

    @Test func bundleInventory() throws {
        let report = try AppBundleReport.inspect(URL(filePath: "/System/Applications/Calculator.app"))
        #expect(report.identifier?.lowercased() == "com.apple.calculator")
        #expect(report.version != nil)
        #expect(MacAppTools.all.contains { $0.spec.name == "app_bundle" })
        #expect(throws: ToolFailure.self) { try AppBundleReport.inspect(URL(filePath: "/bin/ls")) }
    }

    @Test func pagesAndSearch() throws {
        let button = UINode(role: "AXButton", title: "Открыть", identifier: "OKButton")
        var page = try AXPage(.object(["offset": .number(700), "limit": .number(1), "query": .string("откр")]))
        let skipped = page.include(button, index: 700)
        let found = page.include(button, index: 701)
        #expect(!skipped && found)
        #expect(page.finished(701))
        var search = try AXPage(.object(["query": .string("okbutton")]))
        #expect(!search.finished(700))
        let match = search.include(button, index: 702)
        #expect(match)
        #expect(throws: ToolFailure.self) { try AXPage(.object(["offset": .number(-1)])) }
        #expect(throws: ToolFailure.self) { try AXPage(.object(["limit": .number(1.5)])) }
    }
}

extension AppInspectionTests {
    @Test func machOInventory() async throws {
        let report = try await AppMachO.inspect(URL(filePath: "/System/Applications/Calculator.app"))
        #expect(report.layout.contains("Section __text:"))
        #expect(!report.symbols.isEmpty)
        #expect(!report.incomplete)
        #expect(MacAppTools.all.contains { $0.spec.name == "app_macho" })
        await #expect(throws: ToolFailure.self) { try await AppMachO.inspect(URL(filePath: "/bin/ls")) }
    }

    @Test func symbolSearchPreservesArchitecture() {
        let report = AppMachO.parse(layout: "", output: """
        App (for architecture arm64):
        (undefined) external _first (from Foundation)
        App (for architecture x86_64):
        000000010 (__TEXT,__text) external _second
        (undefined) external _partial
        … [100 bytes of output left out] …
        (undefined) external _unknown
        """)
        #expect(report.incomplete)
        #expect(report.symbols.count == 2)
        #expect(report.matching("FOUNDATION").first?.architecture == "arm64")
        #expect(report.matching("x86_64").first?.entry.hasSuffix("_second") == true)
        #expect(report.matching("_unknown").isEmpty)
        let thin = AppMachO.parse(layout: "", output: "(undefined) external _single", singleArchitecture: "arm64")
        #expect(thin.matching("arm64").first?.entry.hasSuffix("_single") == true)
    }
}

extension AppInspectionTests {
    @Test func runtimeManifests() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let resources = root.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let package = Data(#"{"name":"demo","version":"2","main":"index.js","dependencies":{"lib":"1"},"optionalDependencies":{"fsevents":"2"}}"#.utf8)
        let archive = resources.appending(path: "app.asar")
        func writeArchive(_ offset: String) throws {
            let header = Data("""
            {"files":{"package.json":{"size":\(package.count),"offset":"\(offset)"}}}
            """.utf8)
            let padding = (4 - header.count % 4) % 4
            let length = header.count + padding + 8
            var data = Data()
            for word in [4, length, length - 4, header.count] {
                withUnsafeBytes(of: UInt32(word).littleEndian) { data.append(contentsOf: $0) }
            }
            try (data + header + Data(count: padding + 2) + package).write(to: archive)
        }
        try writeArchive("2")
        #expect(AppManifests.read(root) == ["Resources/app.asar", "demo@2", "main = index.js", "lib 1", "fsevents 2 (optional)"])
        try writeArchive(String(UInt64.max))
        #expect(AppManifests.read(root).isEmpty)
        try package.write(to: resources.appending(path: "package.json"))
        let config = #"{"runtimeOptions":{"tfm":"net8.0","framework":{"name":"Core","version":"8"}}}"#
        try Data(config.utf8).write(to: resources.appending(path: "Demo.runtimeconfig.json"))
        let rows = AppManifests.read(root)
        #expect(rows.contains("demo@2"))
        #expect(rows.contains("Core 8"))
    }
}

extension AppInspectionTests {
    @Test func mobileArchives() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func archive(_ name: String, _ paths: [String]) async throws -> MobilePackage {
            for path in paths {
                let url = root.appending(path: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if path.hasSuffix("PrivacyInfo.xcprivacy") {
                    try PropertyListSerialization.data(fromPropertyList: ["NSPrivacyTracking": false], format: .binary, options: 0).write(to: url)
                } else if path == "Payload/My App.app/Info.plist" {
                    let info = ["CFBundleIdentifier": "org.example.demo", "NSCameraUsageDescription": "Камера"]
                    try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: url)
                } else {
                    try Data("fixture".utf8).write(to: url)
                }
            }
            let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", name] + paths, in: root)
            try #require(result.status == 0)
            return try await MobilePackage.inspect(root.appending(path: name))
        }
        let apk = try await archive("Demo.apk", ["AndroidManifest.xml", "classes.dex", "classes2.dex", "lib/arm64-v8a/libdemo.so"])
        #expect(apk.libraries == ["arm64-v8a/libdemo.so"])
        #expect(apk.modules == ["classes.dex", "classes2.dex"])
        let ipa = try await archive("Demo.ipa", ["Info.plist", "PrivacyInfo.xcprivacy", "Frameworks/A.framework/A", "Frameworks/A.framework/Info.plist",
                                                "Frameworks/A.framework/PrivacyInfo.xcprivacy",
                                                "PlugIns/B.appex/PrivacyInfo.xcprivacy", "PlugIns/B.appex/Info.plist"].map { "Payload/My App.app/" + $0 })
        #expect(ipa.privacy?.contains("NSPrivacyTracking [0] false") == true)
        #expect(ipa.privacy?.filter { $0.hasSuffix(".xcprivacy") }.count == 3)
        #expect(ipa.privacy?.first == "Payload/My App.app/PrivacyInfo.xcprivacy")
        #expect(ipa.privacyIncomplete == nil)
        #expect(ipa.manifestDetails == ["CFBundleIdentifier = org.example.demo", "NSCameraUsageDescription = Камера"])
        let xml = try await ipa.decodedManifest(at: root.appending(path: "Demo.ipa"))
        #expect(xml.contains("<key>NSCameraUsageDescription</key>"))
        #expect(xml.contains("<string>Камера</string>"))
        #expect(ipa.libraries == ["A.framework"])
        #expect(ipa.modules == ["B.appex"])
        #expect(throws: ToolFailure.self) { try MobilePackage.inventory("classes.dex", android: true) }
        #expect(throws: ToolFailure.self) { try MobilePackage.inventory("Other/A.app/Info.plist", android: false) }
    }
}

extension AppInspectionTests {
    @Test(.enabled(if: AndroidSDK.find()?.root != nil))
    func compiledAndroidManifest() async throws {
        let sdk = try #require(AndroidSDK.find()?.root)
        let manager = FileManager.default
        func newest(_ folder: String, _ file: String) throws -> String? {
            let path = sdk + "/" + folder
            guard manager.fileExists(atPath: path) else { return nil }
            return try manager.contentsOfDirectory(atPath: path).sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                .map { path + "/" + $0 + "/" + file }.first { manager.fileExists(atPath: $0) }
        }
        guard let tool = try newest("build-tools", "aapt2"), let jar = try newest("platforms", "android.jar") else { return }
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let xml = """
        <manifest xmlns:android="http://schemas.android.com/apk/res/android" package="org.example.demo">
          <uses-sdk android:minSdkVersion="24"/>
          <uses-permission android:name="android.permission.CAMERA"/>
          <application android:label="Demo">
            <service android:name=".Sync" android:exported="false"/>
          </application>
        </manifest>
        """
        try Data(xml.utf8).write(to: root.appending(path: "AndroidManifest.xml"))
        let values = root.appending(path: "res/values")
        try manager.createDirectory(at: values, withIntermediateDirectories: true)
        let strings = #"<resources><string name="demo_title">Demo</string></resources>"#
        try Data(strings.utf8).write(to: values.appending(path: "strings.xml"))
        let compiled = try await ProcessRunner.run(tool, ["compile", "--dir", "res", "-o", "res.zip"], in: root)
        try #require(compiled.status == 0, "\(compiled.output)")
        let linked = try await ProcessRunner.run(tool, ["link", "-I", jar, "--manifest", "AndroidManifest.xml", "-o", "Demo.apk", "res.zip"], in: root)
        try #require(linked.status == 0, "\(linked.output)")
        let report = try await MobilePackage.inspect(root.appending(path: "Demo.apk"))
        if APKInspection.buildTool("apksigner") != nil, AndroidBuildTool.javaHome() != nil {
            #expect(report.apk?.verification == .rejected)
        }
        let tree = try await report.decodedManifest(at: root.appending(path: "Demo.apk"))
        #expect(tree.contains("E: manifest"))
        #expect(report.apk?.resourceTable?.contains { $0.contains("string/demo_title") } == true)
        #expect(report.apk?.components?.contains { $0.contains("service") && $0.contains(".Sync") } == true)
        #expect(tree.contains("android.permission.CAMERA"))
        #expect(report.manifestDetails.contains { $0.contains("org.example.demo") })
        #expect(report.manifestDetails.contains { $0.contains("android.permission.CAMERA") })
    }
}

extension AppInspectionTests {
    @Test func compiledARMFunction() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Demo", "CFBundlePackageType": "APPL"],
                                                        format: .xml, options: 0)
        try plist.write(to: root.appending(path: "Contents/Info.plist"))
        let code = "unsigned sum(unsigned a, unsigned b) { return a+b+3; } int main(void) { return 0; }"
        let assembly = """
        .text
        .globl _loop
        _loop:
            ldr w0, [x1, #4]
        Lagain:
            add w0, w0, #1
            subs w2, w2, #1
            b.ne Lagain
            str w0, [x1]
            ret

        """
        try Data(assembly.utf8).write(to: folder.appending(path: "loop.s"))
        let build = try await ProcessRunner.run("/usr/bin/xcrun", ["clang", "-arch", "arm64", "-O2", "loop.s", "-x", "c", "-", "-o", "Demo"],
                                                in: folder, input: Data(code.utf8))
        try #require(build.status == 0, "\(build.output)")
        let report = try await AppMachO.inspect(root)
        let symbol = try #require(report.symbols.first { $0.functionName == "_sum" })
        let loop = try #require(report.symbols.first { $0.functionName == "_loop" })
        let decoded = try await loop.pseudocode(in: root)
        #expect(decoded?.contains("} while (cmp != 0);") == true)
        #expect(decoded?.contains("w0 = *(uint32_t *)(x1 + 0x4);") == true)
        let text = try await symbol.pseudocode(in: root)
        #expect(text == "uint32_t v0 = arg0 + arg1;\nuint32_t v1 = v0 + 0x3U;\nreturn v1;")
    }

    @Test func armMultiplyAccumulate() {
        func decode(_ text: String) -> String? {
            AppMachO.Symbol.translate("_demo:\n" + text, name: "_demo", address: 16)
        }
        #expect(decode("10 madd w0, w1, w2, w0\n14 ret") == "uint32_t v0 = arg0 + arg1 * arg2;\nreturn v0;")
        #expect(decode("10 msub x0, x1, x2, xzr\n14 ret")?.contains("0 - arg1 * arg2") == true)
        #expect(decode("10 ldr x1, [x2]\n14 msub x0, x1, x2, x3\n18 ret")?.contains("x0 = x3 - x1 * x2;") == true)
        #expect(decode("10 madd w0, x1, w2, w3\n14 ret") == nil)
        #expect(decode("10 msub x0, x1, #2, x3\n14 ret") == nil)
    }

    @Test func incompleteARMFunctions() {
        for instruction in ["bl _other", "ldr w0, [x1], #4", "add w0, w0, w1, lsl #2", "add x0, x0, x1", "mov w0, w9"] {
            let code = "_demo:\n10 mov w0, #1\n14 " + instruction + "\n18 ret"
            #expect(AppMachO.Symbol.translate(code, name: "_demo", address: 16) == nil)
        }
        #expect(AppMachO.Symbol.translate("_demo:\n10 mov w0, #1\n18 ret", name: "_demo", address: 16) == nil)
    }
}

extension AppInspectionTests {
    @Test func armControlFlow() {
        func decode(_ body: String) -> String? {
            AppMachO.Symbol.translate("_demo:\n" + body, name: "_demo", address: 16)
        }
        let loop = decode("10 ldr w0, [x1, #4]\n14 add w0, w0, #1\n18 subs w2, w2, #1\n1c b.ne 0x14\n20 str w0, [x1]\n24 ret")
        #expect(loop?.contains("do {\n    w0 = w0 + 1;") == true)
        #expect(loop?.contains("} while (cmp != 0);") == true)
        #expect(loop?.contains("*(uint32_t *)(x1) = w0;") == true)
        #expect(decode("10 cbz w1, 0x1c\n14 mov w0, #1\n18 ret\n1c mov w0, #2\n20 ret")?.contains("}\nw0 = 2;") == true)
        #expect(decode("10 mov w0, #0\n14 cbz w1, 0x24\n18 add w0, w0, #1\n1c sub w1, w1, #1\n20 b 0x14\n24 ret")?.contains("for (; w1 != 0; --w1)") == true)
        #expect(decode("10 mov w0, #0\n14 cbz w1, 0x20\n18 sub w1, w1, #2\n1c b 0x14\n20 ret")?.contains("while (") == true)
        #expect(decode("10 cbz w1, 0x1c\n14 mov w0, #1\n18 b 0x20\n1c mov w0, #2\n20 ret")?.contains("} else {") == true)
        for target in ["0xc", "0x13", "0x20"] {
            #expect(decode("10 mov w0, #1\n14 cbz w1, " + target + "\n18 ret") == nil)
        }
    }
}

extension AppInspectionTests {
    @Test func wasmIntegerBody() {
        let data = Data([0,97,115,109,1,0,0,0, 1,7,1,96,2,127,127,1,127, 3,2,1,0,
                         10,9,1,7,0,32,0,32,1,107,11])
        #expect(WebAssembly.decode(data)?.contains("return (arg0 - arg1);") == true)
        for length in 0..<data.count { #expect(WebAssembly.decode(data.prefix(length)) == nil) }
        var invalid = data
        invalid[invalid.count - 3] = 2
        #expect(WebAssembly.decode(invalid) == nil)
    }

    @Test func wasmLayoutOutsideSubset() throws {
        // Custom section, imported function and memory, one f64 function type, an export.
        let data = Data([0,97,115,109,1,0,0,0, 0,4,3,0x6e,0x61,0x6d,
                         1,5,1,96,1,124,0,
                         2,19,2, 3,101,110,118,1,102,0,0, 3,101,110,118,1,109,2,1,1,2,
                         3,2,1,0, 7,5,1,1,103,0,1,
                         10,4,1,2,0,11])
        #expect(WebAssembly.decode(data) == nil)
        let text = try #require(WebAssembly.layout(data))
        #expect(text.contains("custom \"nam\"") && text.contains("import offset=") && text.contains("count=2"))
        #expect(text.contains("import func env.f") && text.contains("import memory env.m") && text.contains("export func g"))
        #expect(WebAssembly.layout(data, nameLimit: 1)?.contains("… 2 more names not shown") == true)
        for length in 9..<data.count where ![14, 21, 42, 46, 53].contains(length) { #expect(WebAssembly.layout(data.prefix(length)) == nil) }
    }

    @Test func intelIntegerBody() {
        let code = "_sum:\n10 pushq %rbp\n11 movq %rsp, %rbp\n14 leal (%rdi,%rsi), %eax\n17 addl $0x3, %eax\n1a popq %rbp\n1b retq"
        #expect(AppMachO.Symbol.intel(code, name: "_sum", address: 16) == "uint32_t v0 = arg0 + arg1;\nuint32_t v1 = v0 + 0x3U;\nreturn v1;")
        #expect(AppMachO.Symbol.intel(code.replacingOccurrences(of: "addl", with: "callq"), name: "_sum", address: 16) == nil)
    }
}

extension AppInspectionTests {
    @Test func nestedARMAndCalls() {
        let listing = "_f:\n10 mov w0, #0\n14 cbz w1, 0x24\n18 cbz w2, 0x20\n1c lsl w0, w2, #1\n20 add w0, w0, #1\n24 ret"
        let text = AppMachO.Symbol.translate(listing, name: "_f", address: 16)
        #expect(text?.contains("    if (!(w2 == 0)) {\n        w0 = w2 << 1;") == true)
        let call = "_f:\n10 stp x29, x30, [sp, #-0x10]!\n14 mov x29, sp\n18 bl _plus\n1c add w0, w0, #0x2\n20 ldp x29, x30, [sp], #0x10\n24 ret"
        #expect(AppMachO.Symbol.translate(call, name: "_f", address: 16)?.contains("_plus(") == true)
        #expect(AppMachO.Symbol.translate(call.replacingOccurrences(of: "ldp", with: "nop"), name: "_f", address: 16) == nil)
    }

    @Test func nestedWasmCalls() {
        let header: [UInt8] = [0,97,115,109,1,0,0,0, 1,6,1,96,1,127,1,127, 3,3,2,0,0]
        let helper: [UInt8] = [0,32,0,65,1,116,11]
        let body: [UInt8] = [0,32,0,4,127,32,0,69,4,127,65,1,5,32,0,16,0,11,5,65,0,11,11]
        let section = [2, UInt8(helper.count)] + helper + [UInt8(body.count)] + body
        var data = Data(header + [10, UInt8(section.count)] + section)
        #expect(WebAssembly.decode(data)?.contains("(arg0 ? ((arg0 == 0) ? 1U : f0(arg0)) : 0U)") == true)
        data[data.count - 7] = 9
        #expect(WebAssembly.decode(data) == nil)
    }

    @Test(arguments: ["aarch64", "x86_64"])
    func elfObject(architecture: String) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".o")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = "unsigned sum(unsigned a, unsigned b) { return a+b+3; }"
        let build = try await ProcessRunner.run("/usr/bin/xcrun", ["clang", "-target", architecture + "-linux-gnu", "-O2",
            "-x", "c", "-", "-c", "-o", file.path], input: Data(source.utf8))
        try #require(build.status == 0, "\(build.output)")
        let text = try await ELFInspection.pseudocode(in: file)
        #expect(text.contains("sum @ 0x0"))
        #expect(text.contains("arg0 + arg1"))
    }
}

extension AppInspectionTests {
    @Test func savedInspection() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let json = """
        {"id":"\(UUID())","date":"2026-12-31T12:00:00Z","name":"Demo","source":"file:///tmp/other",
         "binary":{"executable":"Demo","binary":"arm64","signing":"","libraries":""},
         "machO":{"layout":"","symbols":[{"architecture":"arm64","entry":"10 (__TEXT,__text) external _sum"}],"incomplete":false}}
        """
        try Data(json.utf8).write(to: file)
        let snapshot = try InspectionSnapshot.read(file)
        let current = try #require(snapshot.machO)
        let previous = AppMachO.parse(layout: "", output: "20 (__TEXT,__text) external _sum\n30 (__TEXT,__text) external _old", singleArchitecture: "arm64")
        #expect(current.functionChanges(from: previous) == ["− arm64  _old"])
        #expect(previous.functionChanges(from: current) == ["+ arm64  _old"])
        #expect(current.functionChanges(from: AppMachO(layout: "", symbols: [], incomplete: true)) == nil)
        try Data("{}".utf8).write(to: file)
        #expect(throws: (any Error).self) { try InspectionSnapshot.read(file) }
    }
}

extension AppInspectionTests {
    @Test func sessionRestoration() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID()
        let record = """
        {"id":"\(id)","date":"2026-12-31T12:00:00Z","name":"Demo","source":"file:///tmp/other",
         "binary":{"executable":"Demo","binary":"arm64","signing":"","libraries":""},
         "functions":{"arm64  _sum":"return 1;"}}
        """
        func write(_ records: [String], version: Int = 1, selection: UUID) throws {
            let json = """
            {"version":\(version),"selected":"\(selection)","records":[\(records.joined(separator: ","))]}
            """
            try Data(json.utf8).write(to: file)
        }
        try write([record], selection: id)
        let session = try InspectionSnapshot.readSession(file)
        #expect(session.selected == id)
        #expect(session.records.first?.functions?["arm64  _sum"] == "return 1;")
        #expect(session.records.first?.binary?.scope == nil)
        let shared = """
        {"id":"\(id)","date":"2026-12-31T12:00:00Z","name":"Demo",
         "binary":{"executable":"Demo","binary":"arm64","signing":"","libraries":"","sourceName":"Demo.app",
                   "scope":"staticMetadata","limitations":["signatureAndTrustUnverified"]}}
        """
        try write([shared], selection: id)
        let binary = try #require(InspectionSnapshot.readSession(file).records.first?.binary)
        #expect(binary.sourceName == "Demo.app" && binary.scope == "staticMetadata")
        #expect(binary.limitations == ["signatureAndTrustUnverified"])
        try write([record, record], selection: id)
        #expect(throws: CocoaError.self) { try InspectionSnapshot.readSession(file) }
        try write([record], version: 2, selection: id)
        #expect(throws: CocoaError.self) { try InspectionSnapshot.readSession(file) }
        try write([record], selection: UUID())
        #expect(throws: CocoaError.self) { try InspectionSnapshot.readSession(file) }
    }

    @Test func pseudocodeRange() {
        #expect(AppMachO.pseudocodeDifference(from: "a\nb\nc", to: "a\nd\nc") == "@@ 2 @@\n- b\n+ d")
        #expect(AppMachO.pseudocodeDifference(from: "a\nc", to: "a\nb\nc") == "@@ 2 @@\n+ b")
        #expect(AppMachO.pseudocodeDifference(from: "a\nb", to: "a") == "@@ 2 @@\n- b")
        #expect(AppMachO.pseudocodeDifference(from: "a", to: "a") == "a")
    }

    @Test func separatedPseudocodeChanges() {
        let shifted = AppMachO.pseudocodeDifference(from: "a\nb\nc", to: "x\na\nb\ny")
        #expect(shifted == "@@ 1 @@\n+ x\n@@ -3 +4 @@\n- c\n+ y")
        let accents = AppMachO.pseudocodeDifference(from: "a\né\nb", to: "x\ne\u{301}\ny")
        #expect(accents.utf8.elementsEqual("@@ 1 @@\n- a\n- é\n- b\n+ x\n+ e\u{301}\n+ y".utf8))
        let middle = String(repeating: "same\n", count: 260)
        let large = AppMachO.pseudocodeDifference(from: "a\n\(middle)b", to: "x\n\(middle)y")
        #expect(large.contains("- same\n- same"))
    }

    @Test func retainedEvidenceSource() throws {
        let response = """
        {"result":{"structuredContent":{"summary":{"evidence_id":"page","normalized_result":{
          "parent_evidence_id":"original","coverage":{"next_offset":128}}},
          "delivery":{"next":{"arguments":{"source":{"kind":"retained-evidence","evidence_id":"original",
          "path":"/private/input"},"view":{"kind":"native","facet":"pseudocode","offset":0,"limit":128}}}}}}}
        """
        let report = try ArtifactInspection.reaResponse(Data(response.utf8))
        #expect(report.groups.last?.rows == ["source.evidence_id = original", "view = native",
                                             "facet = pseudocode", "offset = 0", "limit = 128", "next_offset = 128"])
        let encoded = try JSONEncoder().encode(report)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("/private/input"))
        let error = """
        {"error":{"message":"limit","data":{"next":{"arguments":{"source":{
        "kind":"retained-evidence","evidence_id":"ev1"},"view":{"kind":"evidence-json"}}}}}}
        """
        let failed = try ArtifactInspection.reaResponse(Data(error.utf8))
        #expect(failed.groups.last?.rows == ["source.evidence_id = ev1", "view = evidence-json"])
    }

    /// Errors shaped as REA's docs/error-contract.schema.json (checked against it, 2027-01-01): cancellation and
    /// timeout stay apart, and kept partial work is named by reference only.
    @Test func savedErrorContract() throws {
        let cancelled = """
        {"error":{"code":"cancelled","category":"cancelled","message":"Cancelled before completion.","retryable":true,
        "retry_class":"same_call","remediation":{"action":"Read the partial record."},
        "details":{"partial_observation":{"kind":"retained-evidence","evidence_id":"ev_1"}}}}
        """
        let report = try ArtifactInspection.reaResponse(Data(cancelled.utf8))
        #expect(report.incomplete)
        #expect(report.groups[0].rows == ["cancelled", "Cancelled before completion.", "category = cancelled", "retryable = true"])
        #expect(report.groups[1].rows == ["retry_class = same_call", "partial_observation = retained-evidence",
                                          "partial_observation.evidence_id = ev_1", "remediation.action = Read the partial record."])
        let timeout = """
        {"error":{"code":"provider_timeout","category":"timeout","message":"Provider deadline reached.","retryable":true,
        "retry_class":"change_first","remediation":{"action":"Raise analysis_timeout_ms."},
        "recovery":{"kind":"inspect_timeout_state","operation":"decompile_function","timeout_ms":30000}}}
        """
        let timedOut = try ArtifactInspection.reaResponse(Data(timeout.utf8))
        #expect(timedOut.groups[0].rows.contains("category = timeout"))
        #expect(timedOut.groups[1].rows == ["retry_class = change_first", "kind = inspect_timeout_state", "operation = decompile_function",
                                            "timeout_ms = 30000", "remediation.action = Raise analysis_timeout_ms."])
    }

    @Test func savedBundleDiscovery() throws {
        let compact = """
        {"result":{"structuredContent":{"kind":"evidence-bundle-summary-compact","matching_records":3,"total_retained_records":9,
        "groups":[{"operation":"analyze_function","target_sha256":"aa"}],
        "records":[{"group":0,"evidence_id":"ev_a"},{"group":0,"evidence_id":"ev_b","operation":"decompile_function"}],
        "page":{"offset":0,"limit":2,"next_offset":2}}}}
        """
        let summary = try ArtifactInspection.reaResponse(Data(compact.utf8))
        #expect(summary.format == "REA bundle summary" && summary.incomplete)
        #expect(summary.groups[0].rows == ["matching_records = 3", "total_retained_records = 9", "next_offset = 2"])
        #expect(summary.groups[1].rows == ["[0] \"ev_a\" \"analyze_function\"", "[1] \"ev_b\" \"decompile_function\""])
        let selected = """
        {"kind":"evidence-record-selection","matching_records":1,"total_retained_records":9,"next_offset":null,
        "missing_evidence_links":["ev_gone"],
        "records":[{"evidence_id":"ev_a","operation":"analyze_function","normalized_result":{"n":1},"raw_result":{}}]}
        """
        let selection = try ArtifactInspection.reaResponse(Data(selected.utf8))
        #expect(selection.format == "REA record selection" && !selection.incomplete)
        #expect(selection.groups.map(\.key) == ["selection", "records", "records[0].normalized_result", "missing_evidence_links"])
        let progress = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":1,"progress":3,"message":"waiting for provider"}}"#
        let status = try ArtifactInspection.reaResponse(Data(progress.utf8))
        #expect(status.groups[0].rows == ["progress = 3", "message = waiting for provider"])
        let cleanup = #"{"error":{"code":"cleanup_incomplete","message":"m","recovery":{"kind":"retry_cleanup","operation":"close_binary"},"details":{"cleanup_history":[{},{}]}}}"#
        #expect(try ArtifactInspection.reaResponse(Data(cleanup.utf8)).groups[1].rows ==
                ["kind = retry_cleanup", "operation = close_binary", "cleanup_history = 2"])
    }

    @Test func savedRecoveryHints() throws {
        let error = """
        {"error":{"message":"budget","retry_class":"inspect","details":{"reported_limits":{"agent_budget":{
        "next":{"arguments":{"evidence_id":"e1","path":"/private","view":{"kind":"facts","offset":4}}}}}}}}
        """
        let report = try ArtifactInspection.reaResponse(Data(error.utf8))
        #expect(report.incomplete)
        #expect(report.groups.last?.rows == ["evidence_id = e1", "view = facts", "offset = 4", "retry_class = inspect"])
        let summary = """
        {"summary":{"evidence_id":"s","normalized_result":{"parent_evidence_id":"p"}},
         "delivery":{"next":{"arguments":{"evidence_id":"p","view":{"limit":5}}}}}
        """
        let partial = try ArtifactInspection.reaResponse(Data(summary.utf8))
        #expect(partial.groups.last?.rows == ["evidence_id = p", "limit = 5"])
    }
}

extension AppInspectionTests {
    @Test func unresolvedSessionMetadata() throws {
        let reply = """
        {"result":{"structuredContent":{"evidence_id":"saved","session_metadata_ref":{"path":"/private/cache"},
        "normalized_result":{"coverage":{"next_offset":false}},"raw_result":null,
        "delivery":{"next":{"arguments":{"view":{"offset":true,"limit":8}}}}}}}
        """
        let report = try ArtifactInspection.reaResponse(Data(reply.utf8))
        #expect(report.incomplete)
        #expect(report.format == "REA metadata reference")
        #expect(report.groups.last?.rows == ["limit = 8"])
        #expect(report.groups.first { $0.key == "recovery" }?.rows.last == "evidence_id = saved")
        #expect(!report.groups.flatMap(\.rows).joined().contains("/private/cache"))
        let invalid = #"{"evidence_id":"saved","session_metadata_ref":null,"normalized_result":{},"raw_result":null}"#
        #expect(throws: CocoaError.self) { try ArtifactInspection.reaResponse(Data(invalid.utf8)) }
    }
}

extension AppInspectionTests {
    /// A real universal iOS executable, ad-hoc signed with CarPlay entitlements, in an IPA with a CarPlay scene.
    @Test func ipaSignedEntitlementsAndCarPlay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = root.appending(path: "Payload/Car.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var slices = [String]()
        for target in ["arm64-apple-ios17.0", "x86_64-apple-ios17.0-simulator"] {
            let out = root.appending(path: target).path
            let build = try await ProcessRunner.run("/usr/bin/xcrun", ["--sdk", target.hasSuffix("simulator") ? "iphonesimulator" : "iphoneos",
                                                                      "clang", "-target", target, "-x", "c", "-", "-o", out],
                                                    timeout: .seconds(120), input: Data("int main(void) { return 0; }".utf8))
            try #require(build.status == 0, "\(build.output)")
            slices.append(out)
        }
        let binary = app.appending(path: "Car").path
        let lipo = try await ProcessRunner.run("/usr/bin/xcrun", ["lipo", "-create"] + slices + ["-output", binary])
        try #require(lipo.status == 0, "\(lipo.output)")
        let entitlements = root.appending(path: "e.plist")
        try PropertyListSerialization.data(fromPropertyList: ["com.apple.developer.carplay-maps": true,
                                                              "application-identifier": "TEAM.org.example.car"],
                                           format: .xml, options: 0).write(to: entitlements)
        let sign = try await ProcessRunner.run("/usr/bin/codesign", ["-s", "-", "-f", "--entitlements", entitlements.path, binary])
        try #require(sign.status == 0, "\(sign.output)")
        let info: [String: Any] = [
            "CFBundleIdentifier": "org.example.car", "CFBundleExecutable": "Car",
            "UIApplicationSceneManifest": ["UISceneConfigurations": [
                "CPTemplateApplicationSceneSessionRoleApplication": [["UISceneDelegateClassName": "CarSceneDelegate"]],
                "UIWindowSceneSessionRoleApplication": [["UISceneDelegateClassName": "SceneDelegate"]]]]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: app.appending(path: "Info.plist"))
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "Car.ipa", "Payload"], in: root)
        try #require(zip.status == 0)

        let report = try await MobilePackage.inspect(root.appending(path: "Car.ipa"))
        let ipa = try #require(report.ipa)
        #expect(!ipa.incomplete)
        #expect(ipa.entitlements == ["application-identifier = \"TEAM.org.example.car\"", "com.apple.developer.carplay-maps = true"])
        #expect(ipa.carPlay == ["scene CPTemplateApplicationSceneSessionRoleApplication delegate=CarSceneDelegate",
                                "entitlement com.apple.developer.carplay-maps"])

        // Without a signature the list is empty rather than missing, and a saved report without the fields still decodes.
        let plain = try await ProcessRunner.run("/usr/bin/codesign", ["--remove-signature", binary])
        try #require(plain.status == 0, "\(plain.output)")
        try FileManager.default.removeItem(at: root.appending(path: "Car.ipa"))
        _ = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "Car.ipa", "Payload"], in: root)
        let unsigned = try #require(try await MobilePackage.inspect(root.appending(path: "Car.ipa")).ipa)
        #expect(unsigned.entitlements == [])
        #expect(unsigned.carPlay == ["scene CPTemplateApplicationSceneSessionRoleApplication delegate=CarSceneDelegate"])
        let old = try JSONDecoder().decode(IPAInspection.self, from: Data(#"{"bundles":[],"flutter":[],"incomplete":false}"#.utf8))
        #expect(old.entitlements == nil && old.carPlay == nil)
    }
}
