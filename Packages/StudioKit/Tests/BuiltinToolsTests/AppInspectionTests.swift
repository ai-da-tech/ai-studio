import Foundation
import Testing
@testable import BuiltinTools

struct AppInspectionTests {
    @Test func systemApp() async throws {
        let report = try await AppInspection.inspect(URL(filePath: "/System/Applications/Calculator.app"))
        #expect(report.binary.contains("Mach-O"))
        #expect(report.signing.contains("Identifier="))
        #expect(report.libraries.contains("/usr/lib/"))
        #expect(MacAppTools.all.contains { $0.spec.name == "app_inspect" })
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
        let package = Data(#"{"name":"demo","version":"2","main":"index.js","dependencies":{"lib":"1"}}"#.utf8)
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
        #expect(AppManifests.read(root) == ["Resources/app.asar", "demo@2", "main = index.js", "lib 1"])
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
                if path == "Payload/My App.app/Info.plist" {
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
        let ipa = try await archive("Demo.ipa", ["Info.plist", "Frameworks/A.framework/A", "Frameworks/A.framework/Info.plist",
                                                "PlugIns/B.appex/Info.plist"].map { "Payload/My App.app/" + $0 })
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
          <application android:label="Demo"/>
        </manifest>
        """
        try Data(xml.utf8).write(to: root.appending(path: "AndroidManifest.xml"))
        let linked = try await ProcessRunner.run(tool, ["link", "-I", jar, "--manifest", "AndroidManifest.xml", "-o", "Demo.apk"], in: root)
        try #require(linked.status == 0, "\(linked.output)")
        let report = try await MobilePackage.inspect(root.appending(path: "Demo.apk"))
        let tree = try await report.decodedManifest(at: root.appending(path: "Demo.apk"))
        #expect(tree.contains("E: manifest"))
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
