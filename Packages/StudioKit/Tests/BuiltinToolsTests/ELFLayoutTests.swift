import Foundation
import Testing
@testable import BuiltinTools

struct ELFLayoutTests {
    private func inspect(_ name: String, _ data: Data) async throws -> ArtifactInspection {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name)
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        for copy in [saved, remote] {
            #expect(copy.format == "ELF")
            #expect(copy.limitations == report.limitations)
            #expect(copy.groups.indices.map { copy.groupID(at: $0) } == report.groups.indices.map { report.groupID(at: $0) })
        }
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    /// A position-independent AArch64 executable with an interpreter, dependencies, a build ID and full RELRO.
    private func executable() -> Data {
        var bytes = [UInt8]()
        func u16(_ v: Int) { bytes += withUnsafeBytes(of: UInt16(v).littleEndian, Array.init) }
        func u32(_ v: Int) { bytes += withUnsafeBytes(of: UInt32(v).littleEndian, Array.init) }
        func u64(_ v: Int) { bytes += withUnsafeBytes(of: UInt64(v).littleEndian, Array.init) }
        func pad(_ to: Int) { bytes += [UInt8](repeating: 0, count: to - bytes.count) }
        bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 3] + [UInt8](repeating: 0, count: 8)
        u16(3); u16(183); u32(1); u64(0x5a0); u64(64); u64(0); u32(0)
        u16(64); u16(56); u16(6); u16(64); u16(0); u16(0)
        func segment(_ type: Int, _ flags: Int, _ offset: Int, _ size: Int, _ align: Int = 1) {
            u32(type); u32(flags); u64(offset); u64(offset); u64(offset); u64(size); u64(size); u64(align)
        }
        segment(1, 5, 0, 604, 0x1000)
        segment(3, 4, 400, 27)
        segment(2, 6, 472, 112, 8)
        segment(4, 4, 584, 20, 4)
        segment(0x6474_e551, 6, 0, 0, 16)
        segment(0x6474_e552, 4, 472, 112)
        bytes += Array("/lib/ld-linux-aarch64.so.1".utf8) + [0]
        pad(432)
        bytes += Array("\0libc.so.6\0libdemo.so.1\0$ORIGIN/lib\0".utf8)
        pad(472)
        for (tag, value) in [(1, 1), (14, 11), (29, 24), (5, 432), (10, 36), (0x6fff_fffb, 0x0800_0001), (0, 0)] { u64(tag); u64(value) }
        u32(4); u32(4); u32(3); bytes += Array("GNU".utf8) + [0, 0xde, 0xad, 0xbe, 0xef]
        return Data(bytes)
    }

    @Test func declaredLayoutAndHardening() async throws {
        let report = try await inspect("libdemo.so.1", executable())
        #expect(!report.incomplete)
        #expect(rows(report, "header").contains("machine = AArch64"))
        #expect(rows(report, "header").contains("type = sharedObject"))
        #expect(rows(report, "segments").count == 6)
        #expect(rows(report, "segments")[0].hasPrefix("LOAD r-x offset=0x0"))
        #expect(rows(report, "notes") == ["GNU buildID=deadbeef"])
        #expect(rows(report, "dependencies") == ["interpreter = \"/lib/ld-linux-aarch64.so.1\"", "needed = \"libc.so.6\"",
                                                 "soname = \"libdemo.so.1\"", "runpath = \"$ORIGIN/lib\""])
        let hardening = rows(report, "hardening")
        for row in ["pie = yes", "nonExecutableStack = yes", "relro = full", "bindNow = yes", "textRelocations = no",
                    "writableExecutableSegments = 0", "symbolTable = stripped", "stackProtector = noSymbols"] {
            #expect(hardening.contains(row), "\(row)")
        }
        #expect(report.limitations.contains("hardeningIndicatorsOnly"))
    }

    @Test func truncatedTablesArePartial() async throws {
        let data = executable()
        let report = try await inspect("demo.elf", data.prefix(500))
        #expect(report.incomplete)
        #expect(rows(report, "hardening").contains("relro = partial"))
        await #expect(throws: CocoaError.self) { try await inspect("demo.so", Data("\u{7f}ELF".utf8)) }
        await #expect(throws: CocoaError.self) { try await inspect("demo.so", Data(repeating: 0, count: 64)) }
    }

    @Test func hostExecutableWithoutPack() async throws {
        let report = try await inspect("demo.arm64", executable())
        #expect(rows(report, "hardening").contains("pie = yes"))
    }

    @Test(arguments: ["aarch64", "x86_64"])
    func compiledObject(architecture: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = folder.appending(path: "guarded.o")
        let source = "void use(char *); void fill(const char *in) { char buf[64]; __builtin_strcpy(buf, in); use(buf); }"
        var arguments = ["clang", "-target", architecture + "-linux-gnu", "-O1", "-fstack-protector-all", "-x", "c", "-", "-c", "-o", object.path]
        arguments.insert(architecture == "x86_64" ? "-fcf-protection=full" : "-mbranch-protection=standard", at: 3)
        let build = try await ProcessRunner.run("/usr/bin/xcrun", arguments, input: Data(source.utf8))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect(architecture == "x86_64" ? "guarded.o" : "guarded.ko", Data(contentsOf: object))
        #expect(!report.incomplete)
        #expect(rows(report, "header").contains("type = relocatable"))
        #expect(rows(report, "sections").contains { $0.contains("\".symtab\" SYMTAB") })
        let hardening = rows(report, "hardening")
        #expect(hardening.contains("pie = notApplicable"))
        #expect(hardening.contains("nonExecutableStack = yes"))
        #expect(hardening.contains("stackProtector = yes"))
        #expect(hardening.contains("symbolTable = present"))
        #expect(hardening.contains(architecture == "x86_64" ? "x86Features = IBT,SHSTK" : "aarch64Features = BTI,PAC"))
    }

    @Test(arguments: [4, 5])
    func compiledDebugObject(version: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = folder.appending(path: "debug.o")
        let build = try await ProcessRunner.run("/usr/bin/xcrun", ["clang", "-target", "x86_64-linux-gnu", "-g", "-gdwarf-\(version)",
                                                                  "-std=c11", "-x", "c", "-", "-c", "-o", object.path],
                                                input: Data("int f(int x) { return x + 1; }".utf8))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect("debug.o", Data(contentsOf: object))
        #expect(!report.incomplete)
        let units = rows(report, "compileUnits")
        #expect(units.first == "units = 1")
        #expect(units.count == 2 && units[1].hasPrefix("[0x0] v\(version) compile addressSize=8"))
        #expect(units.count == 2 && units[1].contains("tag=compile") && units[1].contains("language=C11"))
        // Object files keep string offsets in relocations, so names stay unresolved.
        #expect(units.count == 2 && units[1].contains(version == 4 ? "name=strp(unrelocated)" : "name=strx("))
    }

    @Test func versionNeedsAndModuleInfo() async throws {
        var bytes = [UInt8]()
        func u16(_ v: Int) { bytes += withUnsafeBytes(of: UInt16(v).littleEndian, Array.init) }
        func u32(_ v: Int) { bytes += withUnsafeBytes(of: UInt32(v).littleEndian, Array.init) }
        func u64(_ v: Int) { bytes += withUnsafeBytes(of: UInt64(v).littleEndian, Array.init) }
        let dynstr = Array("\0libc.so.6\0GLIBC_2.34\0GLIBC_2.2.5\0".utf8)
        let modinfo = Array("license=GPL\0alias=a\0alias=b\0vermagic=6.1\0".utf8)
        let shstrtab = Array("\0.dynstr\0.gnu.version_r\0.modinfo\0.shstrtab\0".utf8)
        let verneed = 64 + dynstr.count, modinfoAt = verneed + 48, shstrAt = modinfoAt + modinfo.count
        let shoff = shstrAt + shstrtab.count
        bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
        u16(1); u16(62); u32(1); u64(0); u64(0); u64(shoff); u32(0)
        u16(64); u16(56); u16(0); u16(64); u16(5); u16(4)
        bytes += dynstr
        u16(1); u16(2); u32(1); u32(16); u32(0)
        u32(0); u16(0); u16(2); u32(11); u32(16)
        u32(0); u16(2); u16(3); u32(22); u32(0)
        bytes += modinfo + shstrtab
        func section(_ name: Int, _ type: Int, _ offset: Int, _ size: Int, _ link: Int = 0) {
            u32(name); u32(type); u64(0); u64(0); u64(offset); u64(size); u32(link); u32(0); u64(1); u64(0)
        }
        section(0, 0, 0, 0)
        section(1, 3, 64, dynstr.count)
        section(9, 0x6fff_fffe, verneed, 48, 1)
        section(24, 1, modinfoAt, modinfo.count)
        section(33, 3, shstrAt, shstrtab.count)
        let report = try await inspect("demo.ko", Data(bytes))
        #expect(!report.incomplete)
        #expect(rows(report, "symbolVersions") == ["needs \"libc.so.6\": \"GLIBC_2.34\", \"GLIBC_2.2.5\" weak"])
        #expect(rows(report, "moduleInfo") == ["license = \"GPL\"", "vermagic = \"6.1\"", "aliasCount = 2"])
    }

    @Test func moduleVersionsAndSignature() async throws {
        var bytes = [UInt8]()
        func u16(_ v: Int) { bytes += withUnsafeBytes(of: UInt16(v).littleEndian, Array.init) }
        func u32(_ v: Int) { bytes += withUnsafeBytes(of: UInt32(v).littleEndian, Array.init) }
        func u64(_ v: Int) { bytes += withUnsafeBytes(of: UInt64(v).littleEndian, Array.init) }
        func record(_ crc: Int, _ name: String) {
            u64(crc); bytes += Array(name.utf8) + [UInt8](repeating: 0, count: 56 - name.utf8.count)
        }
        let shstrtab = Array("\0__versions\0.shstrtab\0".utf8)
        let versionsAt = 64, shstrAt = versionsAt + 128, shoff = shstrAt + shstrtab.count
        bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
        u16(1); u16(62); u32(1); u64(0); u64(0); u64(shoff); u32(0)
        u16(64); u16(56); u16(0); u16(64); u16(3); u16(2)
        record(0x1234_abcd, "module_layout"); record(0xdead_beef, "printk")
        bytes += shstrtab
        func section(_ name: Int, _ type: Int, _ offset: Int, _ size: Int) {
            u32(name); u32(type); u64(0); u64(0); u64(offset); u64(size); u32(0); u32(0); u64(1); u64(0)
        }
        section(0, 0, 0, 0)
        section(1, 1, versionsAt, 128)
        section(12, 3, shstrAt, shstrtab.count)
        let signature = [UInt8](repeating: 0x30, count: 10)
        bytes += signature + [0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 10] + Array("~Module signature appended~\n".utf8)
        let report = try await inspect("demo.ko", Data(bytes))
        #expect(!report.incomplete)
        #expect(rows(report, "moduleInfo") == ["versionCount = 2", "version module_layout crc=0x1234abcd", "version printk crc=0xdeadbeef"])
        let end = bytes.count - 40
        #expect(rows(report, "moduleSignature") == ["appended = yes verified=no", "idType = PKCS#7", "signatureLength = 10",
                                                     "range = \(end - 10)..<\(end)"])

        // A signature length beyond the file is flagged.
        bytes[bytes.count - 32] = 0xff
        let broken = try await inspect("demo.ko", Data(bytes))
        #expect(broken.incomplete && rows(broken, "moduleSignature").last == "range = outOfFile")
    }

    @Test func versionDefinitions() async throws {
        var bytes = [UInt8]()
        func u16(_ v: Int) { bytes += withUnsafeBytes(of: UInt16(v).littleEndian, Array.init) }
        func u32(_ v: Int) { bytes += withUnsafeBytes(of: UInt32(v).littleEndian, Array.init) }
        func u64(_ v: Int) { bytes += withUnsafeBytes(of: UInt64(v).littleEndian, Array.init) }
        let dynstr = Array("\0libdemo.so\0DEMO_2\0DEMO_1\0".utf8)
        let shstrtab = Array("\0.dynstr\0.gnu.version_d\0.shstrtab\0".utf8)
        let verdef = 64 + dynstr.count, shstrAt = verdef + 64, shoff = shstrAt + shstrtab.count
        bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
        u16(3); u16(62); u32(1); u64(0); u64(0); u64(shoff); u32(0)
        u16(64); u16(56); u16(0); u16(64); u16(4); u16(3)
        bytes += dynstr
        // Base definition naming the library, then DEMO_2 with parent DEMO_1.
        u16(1); u16(1); u16(1); u16(1); u32(0); u32(20); u32(28); u32(1); u32(0)
        u16(1); u16(0); u16(2); u16(2); u32(0); u32(20); u32(0); u32(12); u32(8); u32(19); u32(0)
        bytes += shstrtab
        func section(_ name: Int, _ type: Int, _ offset: Int, _ size: Int, _ link: Int = 0) {
            u32(name); u32(type); u64(0); u64(0); u64(offset); u64(size); u32(link); u32(0); u64(1); u64(0)
        }
        section(0, 0, 0, 0)
        section(1, 3, 64, dynstr.count)
        section(9, 0x6fff_fffd, verdef, 64, 1)
        section(24, 3, shstrAt, shstrtab.count)
        let report = try await inspect("libdemo.so", Data(bytes))
        #expect(!report.incomplete)
        #expect(rows(report, "symbolVersions") == ["defines [1] \"libdemo.so\" base", "defines [2] \"DEMO_2\" parents=\"DEMO_1\""])
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go")))
    func goBinaryBuildInfo() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "module example.com/hello\n\ngo 1.21\n".write(to: folder.appending(path: "go.mod"), atomically: true, encoding: .utf8)
        try "package main\n\nfunc main() { println(\"hi\") }\n".write(to: folder.appending(path: "main.go"), atomically: true, encoding: .utf8)
        var environment = ProcessInfo.processInfo.environment
        environment.merge(["GOOS": "linux", "GOARCH": "amd64", "CGO_ENABLED": "0", "GOFLAGS": "-buildvcs=false"]) { $1 }
        let build = try await ProcessRunner.run("/opt/homebrew/bin/go", ["build", "-o", "hello", "."], in: folder, environment: environment, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect("hello.elf", Data(contentsOf: folder.appending(path: "hello")))
        #expect(!report.incomplete)
        let tools = rows(report, "toolchains")
        #expect(tools.contains("go format = inline"))
        #expect(tools.contains { $0.hasPrefix("go version = \"go1.") })
        #expect(tools.contains("go path = \"example.com/hello\""))
        #expect(tools.contains("go build GOOS=linux") && tools.contains("go build GOARCH=amd64"))
        #expect(tools.contains("go dependencies = 0"))
        #expect(rows(report, "notes").contains { $0.hasPrefix("Go buildID=") })
        let functions = rows(report, "goFunctions")
        #expect(functions.prefix(2) == ["format = 1.20+", "pointerSize = 8"])
        // Entry addresses match the symbol table Go's own nm reads.
        let nm = try await ProcessRunner.run("/opt/homebrew/bin/go", ["tool", "nm", "hello"], in: folder, environment: environment, timeout: .seconds(120))
        try #require(nm.status == 0, "\(nm.output)")
        for symbol in ["main.main", "runtime.main"] {
            let address = try #require(nm.output.split(separator: "\n").first { $0.hasSuffix(" T \(symbol)") }?
                .split(separator: " ").first)
            #expect(functions.contains("function \"\(symbol)\" entry=0x\(address)"))
        }
        #expect(!functions.contains { $0.hasPrefix("package \"type:") })
        #expect(functions.contains { $0.hasPrefix("package \"runtime\" functions=") })
        #expect(functions.contains("package \"main\" functions=1"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/opt/llvm/bin/clang")))
    func amdgpuCodeObject() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = folder.appending(path: "k.o")
        let source = """
        __attribute__((amdgpu_kernel)) void add_one(int *a) { a[0] += 1; }
        __attribute__((amdgpu_kernel)) void scale(float *a, float s) { a[0] *= s; }
        """
        let build = try await ProcessRunner.run("/opt/homebrew/opt/llvm/bin/clang",
                                                ["--target=amdgcn-amd-amdhsa", "-mcpu=gfx906:xnack-", "-nogpulib", "-O2",
                                                 "-x", "c", "-", "-c", "-o", object.path], input: Data(source.utf8))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect("k.o", Data(contentsOf: object))
        #expect(!report.incomplete)
        #expect(rows(report, "header").contains("machine = AMDGPU"))
        let gpu = rows(report, "gpuCodeObject")
        #expect(Array(gpu.prefix(6)) == ["vendor = AMD", "target = gfx906", "runtime = HSA", "codeObjectVersion = 6",
                                         "xnack = off", "sramecc = any"])
        #expect(gpu.contains { $0.hasPrefix("metadata = msgpack bytes=") })
        #expect(Array(gpu.suffix(3)) == ["kernelCount = 2", "kernel \"add_one\"", "kernel \"scale\""])
    }

    /// No NVIDIA assembler here, so the cubin is built by hand: header flags and the per-kernel sections nvcc emits.
    @Test func cudaCubinTargets() async throws {
        var bytes = [UInt8]()
        func u16(_ v: Int) { bytes += withUnsafeBytes(of: UInt16(v).littleEndian, Array.init) }
        func u32(_ v: Int) { bytes += withUnsafeBytes(of: UInt32(v).littleEndian, Array.init) }
        func u64(_ v: Int) { bytes += withUnsafeBytes(of: UInt64(v).littleEndian, Array.init) }
        let shstrtab = Array("\0.shstrtab\0.nv.info.saxpy\0.nv.constant0.saxpy\0.nv.info.reduce\0.nv.shared.reduce\0".utf8)
        let shoff = 64 + shstrtab.count
        bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 51, 7] + [UInt8](repeating: 0, count: 7)
        u16(2); u16(190); u32(1); u64(0); u64(0); u64(shoff); u32(0x0050_0450)
        u16(64); u16(56); u16(0); u16(64); u16(6); u16(1)
        bytes += shstrtab
        func section(_ name: Int, _ type: Int, _ size: Int) {
            u32(name); u32(type); u64(0); u64(0); u64(type == 3 ? 64 : 0); u64(size); u32(0); u32(0); u64(1); u64(0)
        }
        section(0, 0, 0)
        section(1, 3, shstrtab.count)
        for name in [".nv.info.saxpy", ".nv.constant0.saxpy", ".nv.info.reduce", ".nv.shared.reduce"] {
            let at = shstrtab.indices.first { Array(shstrtab[$0...].prefix(name.utf8.count)) == Array(name.utf8) }!
            section(at, 8, 0)
        }
        let report = try await inspect("k.cubin", Data(bytes))
        #expect(!report.incomplete)
        #expect(rows(report, "gpuCodeObject") == [
            "vendor = NVIDIA", "target = sm_80", "runtime = CUDA osABI=51 abiVersion=7", "virtualTarget = compute_80",
            "addressSize = 64", "kernelCount = 2", "constantBanks = 1", "sharedSections = 1", "kernel \"reduce\"", "kernel \"saxpy\""])
    }

    /// A minimal x86-64 core: one PT_NOTE with process info, two threads, a SIGSEGV siginfo and two mapped files.
    private func core(truncateFiles: Bool = false) -> Data {
        var notes = [UInt8]()
        func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
        func note(_ kind: UInt64, _ desc: [UInt8]) {
            notes += le(5, 4) + le(UInt64(desc.count), 4) + le(kind, 4) + Array("CORE\0\0\0\0".utf8)
            notes += desc + [UInt8](repeating: 0, count: (4 - desc.count % 4) % 4)
        }
        var psinfo = [UInt8](repeating: 0, count: 136)
        psinfo[1] = UInt8(ascii: "R")
        psinfo.replaceSubrange(16..<32, with: le(1000, 4) + le(1000, 4) + le(4242, 4) + le(1, 4))
        psinfo.replaceSubrange(40..<45, with: Array("crash".utf8))
        psinfo.replaceSubrange(56..<66, with: Array("crash --go".utf8))
        note(3, psinfo)
        for (tid, signal, rip) in [(4242, 11, 0x401136), (4243, 0, 0x7f00_0000_1000)] as [(UInt64, UInt64, UInt64)] {
            var status = [UInt8](repeating: 0, count: 336)
            status.replaceSubrange(12..<14, with: le(signal, 2))
            status.replaceSubrange(32..<36, with: le(tid, 4))
            status.replaceSubrange((112 + 16 * 8)..<(112 + 17 * 8), with: le(rip, 8))
            status.replaceSubrange((112 + 19 * 8)..<(112 + 20 * 8), with: le(0x7ffe_0000_0100, 8))
            note(1, status)
        }
        note(0x5349_4749, le(11, 4) + le(0, 4) + le(1, 4) + le(0, 4) + le(0xdead_0000, 8) + [UInt8](repeating: 0, count: 104))
        var files = le(2, 8) + le(0x1000, 8)
        files += le(0x400000, 8) + le(0x401000, 8) + le(0, 8) + le(0x401000, 8) + le(0x402000, 8) + le(1, 8)
        files += Array((truncateFiles ? "/opt/crash\0" : "/opt/crash\0/opt/crash\0").utf8)
        note(0x4649_4c45, files)
        var bytes = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
        bytes += le(4, 2) + le(62, 2) + le(1, 4) + le(0, 8) + le(64, 8) + le(0, 8) + le(0, 4)
        bytes += le(64, 2) + le(56, 2) + le(1, 2) + le(64, 2) + le(0, 2) + le(0, 2)
        bytes += le(4, 4) + le(0, 4) + le(120, 8) + le(0, 8) + le(0, 8) + le(UInt64(notes.count), 8) + le(0, 8) + le(4, 8)
        return Data(bytes + notes)
    }

    @Test func recordedLinuxCrash() async throws {
        let report = try await inspect("core.4242", core())
        #expect(!report.incomplete)
        #expect(rows(report, "crash") == ["threads = 2", "pid = 4242", "ppid = 1", "uid = 1000", "state = R",
                                          "command = \"crash\"", "arguments = \"crash --go\"", "crashingThread = tid 4242",
                                          "signal = SIGSEGV(11) code=1 address=0xdead0000", "mappedFiles = 2"])
        let threads = rows(report, "threads")
        #expect(threads.count == 2)
        #expect(threads[0].hasPrefix("thread 0 tid=4242 signal=SIGSEGV(11) r15=0x0"))
        #expect(threads[0].contains(" rip=0x401136 ") && threads[0].contains(" rsp=0x7ffe00000100 "))
        #expect(threads[1].hasPrefix("thread 1 tid=4243 signal=0 ") && threads[1].contains(" rip=0x7f0000001000 "))
        #expect(rows(report, "mappings") == ["0x400000-0x401000 offset=0x0 \"/opt/crash\"",
                                             "0x401000-0x402000 offset=0x1000 \"/opt/crash\""])
        #expect(rows(report, "notes").contains("\"CORE\" type=1 descriptionBytes=336"))

        let cut = try await inspect("crash.core", core(truncateFiles: true))
        #expect(cut.incomplete)
        #expect(rows(cut, "mappings").last == "0x401000-0x402000 offset=0x1000 \"unnamed\"")
    }

    @Test func clangObjectComment() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = folder.appending(path: "c.o")
        let build = try await ProcessRunner.run("/usr/bin/xcrun", ["clang", "-target", "x86_64-linux-gnu", "-x", "c", "-", "-c", "-o", object.path],
                                                input: Data("int f(void) { return 1; }".utf8))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect("c.o", Data(contentsOf: object))
        #expect(rows(report, "toolchains").contains { $0.hasPrefix("comment = \"") && $0.contains("clang version") })
    }

    private func clangObject(_ language: String, _ source: String) async throws -> ArtifactInspection {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = folder.appending(path: "x.o")
        let build = try await ProcessRunner.run("/usr/bin/xcrun", ["clang", "-target", "x86_64-linux-gnu", "-x", language, "-", "-c", "-o", object.path],
                                                input: Data(source.utf8))
        try #require(build.status == 0, "\(build.output)")
        return try await inspect("x.o", Data(contentsOf: object))
    }

    @Test func cppClassesFromDefinedVtables() async throws {
        let report = try await clangObject("c++", """
        namespace shapes { struct Shape { virtual ~Shape(); virtual int area() const; }; Shape::~Shape() {} int Shape::area() const { return 0; } }
        struct Square : shapes::Shape { int area() const override; }; int Square::area() const { return 4; }
        """)
        let classes = rows(report, "cppClasses")
        #expect(classes.first == "classes = 2")
        #expect(classes.contains("shapes::Shape vtable typeinfo typeinfoName"))
        #expect(classes.contains("Square vtable typeinfo typeinfoName"))
        // __cxxabiv1 typeinfo vtables are only referenced, never defined here.
        #expect(!classes.contains { $0.contains("__cxxabiv1") })
    }

    @Test func uniffiScaffoldingExports() async throws {
        let report = try await clangObject("c", """
        int ffi_my_crate_uniffi_contract_version(void) { return 29; }
        void uniffi_my_crate_fn_func_greet(void) {}
        void uniffi_my_crate_fn_method_counter_increment(void) {}
        void uniffi_my_crate_fn_constructor_counter_new(void) {}
        short uniffi_my_crate_checksum_func_greet(void) { return 1; }
        void ffi_my_crate_rustbuffer_alloc(void) {}
        void uniffi_other_fn_func_missing(void);
        void call(void) { uniffi_other_fn_func_missing(); }
        """)
        let uniffi = rows(report, "uniffi")
        #expect(uniffi.contains("crates = my_crate"))
        #expect(uniffi.contains("contractVersionSymbol = true"))
        #expect(uniffi.contains("checksumSymbols = 1"))
        #expect(uniffi.contains("rustBufferSymbols = 1"))
        #expect(uniffi.contains("my_crate func greet"))
        #expect(uniffi.contains("my_crate method counter_increment"))
        #expect(uniffi.contains("my_crate constructor counter_new"))
        #expect(!uniffi.contains { $0.contains("missing") })
        #expect(rows(report, "cppClasses").isEmpty)
    }

    @Test func itaniumTypeNames() {
        #expect(ELFSymbols.demangleType("7Example") == "Example")
        #expect(ELFSymbols.demangleType("N3foo3BarE") == "foo::Bar")
        #expect(ELFSymbols.demangleType("St9exception") == "std::exception")
        #expect(ELFSymbols.demangleType("NSt3__16vectorE") == "std::__1::vector")
        #expect(ELFSymbols.demangleType("N3foo3BarIiEE") == nil)
        #expect(ELFSymbols.demangleType("9Short") == nil)
    }

    @Test func rustMarkersAndGoPointerFormat() {
        let rodata = Data("x/rustc/0123456789abcdef0123456789abcdef01234567/library/core/src/panic.rs\0/h/.cargo/registry/src/index.crates.io-6f17d22bba15001f/serde-json-1.0.120/src/de.rs\0/h/.cargo/registry/src/index.crates.io-6f17d22bba15001f/serde-json-1.0.120/src/ser.rs\0".utf8)
        let rows = ELFToolchains.rustMarkers(symbols: ["_ZN4core9panicking5panic17h0123456789abcdefE", "_ZN4core3fmt5write17h0123456789abcdefE", "_RNvCs1_4demo4main", "_ZN53_$LT$T$u20$as$u20$core..any..Any$GT$7type_id17h0123456789abcdefE", "main"], strings: rodata)
        #expect(rows == ["rustSymbols v0=1 legacy=3", "rustcCommit = 0123456789abcdef0123456789abcdef01234567", "rustSymbolCrate core = 2", "rustSymbolCrate demo = 1", "rustCrate serde-json = 1.0.120"])
        #expect(ELFToolchains.rustMarkers(symbols: ["main", "_ZN3foo3barE"], strings: nil).isEmpty)
        var pointer = Data([0xff]) + Data(" Go buildinf:".utf8) + Data([8, 0])
        pointer += Data(count: 16)
        #expect(ELFToolchains.goBuildInfo(pointer) == ["format = pointer", "version = notRead"])
        #expect(ELFToolchains.goBuildInfo(Data(count: 32)) == nil)
    }

    @Test func linkedUnitsResolveStrings() {
        // Two DWARF 5 compile units sharing one abbreviation: name (strp), producer (string), language (data2), comp_dir (line_strp).
        let abbrev = Data([1, 0x11, 0, 0x03, 0x0e, 0x25, 0x08, 0x13, 0x05, 0x1b, 0x1f, 0, 0, 0])
        let str = Data("\0a.c\0".utf8), lineStr = Data("\0/src\0".utf8)
        func unit(_ producer: String) -> [UInt8] {
            let body: [UInt8] = [5, 0, 1, 8, 0, 0, 0, 0, 1, 1, 0, 0, 0] + Array(producer.utf8) + [0, 0x1c, 0, 1, 0, 0, 0]
            return withUnsafeBytes(of: UInt32(body.count).littleEndian, Array.init) + body
        }
        let first = unit("rustc"), info = Data(first + unit("cc") + [1, 0])
        let summary = DWARFUnits.summarize(.init(info: info, abbrev: abbrev, str: str, lineStr: lineStr))
        #expect(summary.rows == [
            "units = 2 partial",
            "[0x0] v5 compile addressSize=8 length=\(first.count - 4) tag=compile name=\"a.c\" producer=\"rustc\" language=Rust compDir=\"/src\"",
            "[0x\(String(first.count, radix: 16))] v5 compile addressSize=8 length=\(first.count - 7) tag=compile name=\"a.c\" producer=\"cc\" language=Rust compDir=\"/src\""
        ])
        // The trailing two bytes cannot hold a unit header.
        #expect(summary.incomplete)
    }

    @Test func stringIndexesResolveThroughOffsets() {
        // DWARF 5 as clang writes it: str_offsets_base (sec_offset), then name and producer as strx1.
        let abbrev = Data([1, 0x11, 0, 0x72, 0x17, 0x03, 0x25, 0x25, 0x25, 0, 0, 0])
        let body: [UInt8] = [5, 0, 1, 8, 0, 0, 0, 0, 1, 8, 0, 0, 0, 0, 1]
        let info = Data(withUnsafeBytes(of: UInt32(body.count).littleEndian, Array.init) + body)
        let offsets = Data([12, 0, 0, 0, 5, 0, 0, 0, 1, 0, 0, 0, 5, 0, 0, 0])
        let str = Data("\0a.c\0clang\0".utf8)
        let linked = DWARFUnits.summarize(.init(info: info, abbrev: abbrev, str: str, strOffsets: offsets))
        #expect(linked.rows.last?.contains("name=\"a.c\" producer=\"clang\"") == true)
        let object = DWARFUnits.summarize(.init(info: info, abbrev: abbrev, str: str, strOffsets: offsets, relocatable: true))
        #expect(object.rows.last?.contains("producer=strx(1)") == true)
    }
}
