import Foundation
import Testing
@testable import BuiltinTools

struct PELayoutTests {
    private func inspect(_ name: String, _ data: Data) async throws -> ArtifactInspection {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name)
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.format == "PE")
        #expect(remote.groups.indices.map { remote.groupID(at: $0) } == report.groups.indices.map { report.groupID(at: $0) })
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    private func goWindowsBinary() async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "module example.com/win\n\ngo 1.21\n".write(to: folder.appending(path: "go.mod"), atomically: true, encoding: .utf8)
        try "package main\n\nfunc main() { println(\"hi\") }\n".write(to: folder.appending(path: "main.go"), atomically: true, encoding: .utf8)
        var environment = ProcessInfo.processInfo.environment
        environment.merge(["GOOS": "windows", "GOARCH": "amd64", "CGO_ENABLED": "0", "GOFLAGS": "-buildvcs=false"]) { $1 }
        let build = try await ProcessRunner.run("/opt/homebrew/bin/go", ["build", "-o", "win.exe", "."], in: folder, environment: environment, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        return try Data(contentsOf: folder.appending(path: "win.exe"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go")))
    func goExecutableImportsAndCertificate() async throws {
        var binary = try await goWindowsBinary()
        let plain = try await inspect("win.exe", binary)
        #expect(!plain.incomplete)
        let header = rows(plain, "header")
        #expect(header.contains("format = PE32+") && header.contains("machine = x86-64") && header.contains("type = executable"))
        #expect(header.contains("subsystem = windowsConsole") && header.contains("dotNet = absent"))
        #expect(rows(plain, "sections").contains { $0.hasPrefix("\".text\" r-x") })
        #expect(rows(plain, "imports").contains { $0.hasPrefix("\"kernel32.dll\"") && $0.contains("VirtualAlloc") })
        #expect(rows(plain, "hardening").contains("signed = no"))
        #expect(rows(plain, "certificates").isEmpty)

        // Go's function table is found in .rdata; entries match the addresses go tool nm reads.
        let functions = rows(plain, "goFunctions")
        #expect(functions.first == "format = 1.20+")
        #expect(functions.contains("package \"main\" functions=1"))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try binary.write(to: folder.appending(path: "win.exe"))
        let nm = try await ProcessRunner.run("/opt/homebrew/bin/go", ["tool", "nm", "win.exe"], in: folder, timeout: .seconds(120))
        try #require(nm.status == 0, "\(nm.output)")
        for symbol in ["main.main", "runtime.main"] {
            let address = try #require(nm.output.split(separator: "\n").first { $0.hasSuffix(" T \(symbol)") }?
                .split(separator: " ").first)
            #expect(functions.contains("function \"\(symbol)\" entry=0x\(address)"))
        }

        // Append a PKCS#7 record carrying one DER common name and point data directory 4 at it.
        let name = Array("Example Signer".utf8)
        let blob: [UInt8] = [0x30, UInt8(name.count + 7), 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, UInt8(name.count)] + name
        var record = withUnsafeBytes(of: UInt32(8 + blob.count).littleEndian, Array.init) + [0, 2, 2, 0] + blob
        record += [UInt8](repeating: 0, count: (8 - record.count % 8) % 8)
        while binary.count % 8 != 0 { binary.append(0) }
        let tableOffset = binary.count
        binary += record
        let peOffset = Int(binary[0x3c]) | Int(binary[0x3d]) << 8 | Int(binary[0x3e]) << 16
        let entry = peOffset + 24 + 112 + 4 * 8
        binary.replaceSubrange(entry..<entry + 8, with: withUnsafeBytes(of: UInt32(tableOffset).littleEndian, Array.init)
            + withUnsafeBytes(of: UInt32(record.count).littleEndian, Array.init))
        let signed = try await inspect("win.exe", binary)
        let certificates = rows(signed, "certificates")
        #expect(certificates.first?.hasPrefix("PKCS7SignedData revision=0x200 bytes=\(blob.count)") == true)
        #expect(certificates.contains("  commonName = \"Example Signer\""))
        #expect(certificates.contains("  verification = unreadableSignedData"))
        #expect(rows(signed, "hardening").contains("signed = certificateTablePresent"))
    }

    /// Builds Authenticode PKCS#7 like signtool's layout (SpcIndirectDataContent stored as a SEQUENCE, signed attributes
    /// with contentType and messageDigest, RSA/SHA-256 by a self-signed certificate) and appends it as the certificate table.
    private static let authenticodeSigner = #"""
import hashlib, subprocess, sys, os
src, out, work = sys.argv[1], sys.argv[2], sys.argv[3]
def tlv(tag, body):
    n = len(body)
    if n < 0x80: head = bytes([n])
    else:
        b = n.to_bytes((n.bit_length() + 7) // 8, 'big'); head = bytes([0x80 | len(b)]) + b
    return bytes([tag]) + head + body
def oid(text):
    p = [int(x) for x in text.split('.')]; body = bytes([p[0] * 40 + p[1]])
    for v in p[2:]:
        chunk = [v & 0x7f]; v >>= 7
        while v: chunk.insert(0, 0x80 | (v & 0x7f)); v >>= 7
        body += bytes(chunk)
    return tlv(6, body)
seq = lambda *x: tlv(0x30, b''.join(x))
pe = bytearray(open(src, 'rb').read())
while len(pe) % 8: pe.append(0)
po = int.from_bytes(pe[0x3c:0x40], 'little'); opt = po + 24
plus = int.from_bytes(pe[opt:opt + 2], 'little') == 0x20b
entry = opt + (112 if plus else 96) + 32
table = len(pe)
h = hashlib.sha256(); h.update(pe[:opt + 64]); h.update(pe[opt + 68:entry]); h.update(pe[entry + 8:table])
sha256 = seq(oid('2.16.840.1.101.3.4.2.1'), b'\x05\x00')
spc = seq(seq(oid('1.3.6.1.4.1.311.2.1.15'), seq()), seq(sha256, tlv(4, h.digest())))
spc_value = spc[2:] if spc[1] < 0x80 else spc[2 + (spc[1] & 0x7f):]
attrs = seq(oid('1.2.840.113549.1.9.3'), tlv(0x31, oid('1.3.6.1.4.1.311.2.1.4'))) + \
        seq(oid('1.2.840.113549.1.9.4'), tlv(0x31, tlv(4, hashlib.sha256(spc_value).digest())))
open(os.path.join(work, 'attrs'), 'wb').write(tlv(0x31, attrs))
run = lambda *a: subprocess.run(a, cwd=work, check=True, capture_output=True)
run('/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'key.pem', '-subj', '/CN=REA Test Signer', '-days', '2', '-outform', 'DER', '-out', 'cert.der')
run('/usr/bin/openssl', 'dgst', '-sha256', '-sign', 'key.pem', '-out', 'sig', 'attrs')
cert = open(os.path.join(work, 'cert.der'), 'rb').read(); sig = open(os.path.join(work, 'sig'), 'rb').read()
signer = seq(tlv(2, b'\x01'), seq(seq(), tlv(2, b'\x01')), sha256, tlv(0xA0, attrs), seq(oid('1.2.840.113549.1.1.1'), b'\x05\x00'), tlv(4, sig))
signed = seq(tlv(2, b'\x01'), tlv(0x31, sha256), seq(oid('1.3.6.1.4.1.311.2.1.4'), tlv(0xA0, spc)), tlv(0xA0, cert), tlv(0x31, signer))
blob = seq(oid('1.2.840.113549.1.7.2'), tlv(0xA0, signed))
record = (8 + len(blob)).to_bytes(4, 'little') + b'\x00\x02\x02\x00' + blob
record += b'\x00' * ((8 - len(record) % 8) % 8)
pe[entry:entry + 8] = table.to_bytes(4, 'little') + len(record).to_bytes(4, 'little')
open(out, 'wb').write(pe + record)
"""#

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go")))
    func authenticodeVerification() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await goWindowsBinary().write(to: folder.appending(path: "plain.exe"))
        try Self.authenticodeSigner.write(to: folder.appending(path: "sign.py"), atomically: true, encoding: .utf8)
        let work = folder.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let run = try await ProcessRunner.run("/usr/bin/python3", ["-I", folder.appending(path: "sign.py").path,
                                              folder.appending(path: "plain.exe").path, folder.appending(path: "signed.exe").path, work.path],
                                              in: work, timeout: .seconds(60))
        try #require(run.status == 0, "\(run.output)")
        let signed = try Data(contentsOf: folder.appending(path: "signed.exe"))
        let good = rows(try await inspect("win.exe", signed), "certificates")
        #expect(good.contains("  imageDigest = sha256 matches"))
        #expect(good.contains("  contentDigest = sha256 matches"))
        #expect(good.contains("  signature = valid signer=\"REA Test Signer\""))
        #expect(good.contains { $0.hasPrefix("  chain = notTrustedOnThisMac") })
        #expect(good.last?.hasPrefix("verification = firstPKCS7 ") == true)

        // A changed code byte breaks the image digest only; a changed signature byte breaks the signature.
        var code = signed
        code[0x600] ^= 0xff
        let changed = rows(try await inspect("win.exe", code), "certificates")
        #expect(changed.contains { $0.hasPrefix("  imageDigest = sha256 mismatch stored=") })
        #expect(changed.contains("  signature = valid signer=\"REA Test Signer\""))
        var forged = signed
        forged[forged.count - 20] ^= 0xff
        let broken = rows(try await inspect("win.exe", forged), "certificates")
        #expect(broken.contains("  imageDigest = sha256 matches"))
        #expect(broken.contains("  signature = invalid"))
    }

    private func dotNetLibrary() async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try """
        <Project Sdk="Microsoft.NET.Sdk">
          <PropertyGroup><TargetFramework>net10.0</TargetFramework><AssemblyName>Demo</AssemblyName><Version>1.2.3.4</Version></PropertyGroup>
          <ItemGroup><EmbeddedResource Include="note.txt" LogicalName="Demo.note.txt" /></ItemGroup>
        </Project>
        """.write(to: folder.appending(path: "Demo.csproj"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: folder.appending(path: "note.txt"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="utf-8"?><root><resheader name="resmimetype"><value>text/microsoft-resx</value></resheader>\
        <resheader name="version"><value>2.0</value></resheader><data name="Greeting"><value>Hi</value></data></root>
        """.write(to: folder.appending(path: "Strings.resx"), atomically: true, encoding: .utf8)
        try "public class C {}\n".write(to: folder.appending(path: "C.cs"), atomically: true, encoding: .utf8)
        let build = try await ProcessRunner.run("/opt/homebrew/bin/dotnet", ["build", "-c", "Release", "-o", "out", "--nologo"],
                                                in: folder, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        return try Data(contentsOf: folder.appending(path: "out/Demo.dll"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/dotnet")))
    func dotNetManifestResources() async throws {
        var library = try await dotNetLibrary()
        let report = try await inspect("Demo.dll", library)
        #expect(!report.incomplete)
        let managed = rows(report, "dotNet")
        #expect(managed.first == "assembly = \"Demo\" version=1.2.3.4")
        #expect(managed.contains("ilOnly = yes") && managed.contains("metadataVersion = \"v4.0.30319\""))
        #expect(managed.contains("manifestResources = 2"))
        let resources = rows(report, "manifestResources")
        let digest = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"  // sha256("hello\n")
        #expect(resources.contains { $0.hasPrefix("\"Demo.note.txt\" public embedded") && $0.contains("bytes=6 sha256=\(digest)") })
        #expect(resources.contains { $0.hasPrefix("\"Demo.Strings.resources\" public embedded") && $0.hasSuffix(" resourceSet") })

        // Enlarge the first resource's declared length past the resources directory.
        let marker = Data("hello\n".utf8)
        let at = try #require(library.range(of: marker)).lowerBound - 4
        library.replaceSubrange(at..<at + 4, with: [0xff, 0xff, 0xff, 0x0f])
        let broken = try await inspect("Demo.dll", library)
        #expect(broken.incomplete)
        #expect(rows(broken, "manifestResources").contains { $0.contains("unreadable") })
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/zig")))
    func dllExports() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "__declspec(dllexport) int add(int a, int b) { return a + b; }\n__declspec(dllexport) int mul(int a, int b) { return a * b; }\n"
            .write(to: folder.appending(path: "m.c"), atomically: true, encoding: .utf8)
        let build = try await ProcessRunner.run("/opt/homebrew/bin/zig", ["cc", "-target", "x86_64-windows-gnu", "-shared", "-o", "m.dll", "m.c"],
                                                in: folder, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        let report = try await inspect("m.dll", try Data(contentsOf: folder.appending(path: "m.dll")))
        #expect(!report.incomplete)
        #expect(rows(report, "resources").isEmpty && rows(report, "richHeader").isEmpty)
        #expect(rows(report, "header").contains("type = dll"))
        let exports = rows(report, "exports")
        #expect(exports.contains("library = \"m.dll\""))
        #expect(exports.contains { $0.hasPrefix("\"add\" ordinal=") && $0.contains("address=0x") })
        #expect(exports.contains { $0.hasPrefix("\"mul\" ordinal=") })
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/zig")))
    func resourcesAndRichHeader() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "int add(int a, int b) { return a + b; }\n".write(to: folder.appending(path: "m.c"), atomically: true, encoding: .utf8)
        try ("1 VERSIONINFO\nFILEVERSION 1,2,3,4\nPRODUCTVERSION 5,6,0,0\nFILEFLAGSMASK 0x3f\nFILEFLAGS 0x2\nBEGIN\n"
            + "BLOCK \"StringFileInfo\" BEGIN BLOCK \"040904b0\" BEGIN VALUE \"CompanyName\", \"Example Co\"\n"
            + "VALUE \"FileDescription\", \"Demo library\" END END\n"
            + "BLOCK \"VarFileInfo\" BEGIN VALUE \"Translation\", 0x409, 1200 END\nEND\n2 RCDATA { \"hi\" }\nGREETING RCDATA { \"hello\" }\n")
            .write(to: folder.appending(path: "r.rc"), atomically: true, encoding: .utf8)
        let build = try await ProcessRunner.run("/opt/homebrew/bin/zig", ["cc", "-target", "x86_64-windows-gnu", "-shared", "-o", "m.dll", "m.c", "r.rc"],
                                                in: folder, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        var binary = try Data(contentsOf: folder.appending(path: "m.dll"))
        let plain = try await inspect("m.dll", binary)
        #expect(!plain.incomplete)
        let resources = rows(plain, "resources")
        #expect(resources.contains { $0.hasPrefix("version count=1: 1[") })
        #expect(resources.contains { $0.hasPrefix("rcdata count=2: ") && $0.contains("\"GREETING\"[") && $0.contains("2[") })
        #expect(rows(plain, "versionInfo") == ["fileVersion = 1.2.3.4", "productVersion = 5.6.0.0", "flags = prerelease",
                                               "stringTable = 040904b0", "CompanyName = \"Example Co\"",
                                               "FileDescription = \"Demo library\"", "translations = 040904b0"])
        let relocations = rows(plain, "relocations")
        #expect(relocations.contains { $0.hasPrefix("blocks = ") && $0 != "blocks = 0" })
        #expect(relocations.contains { $0.hasPrefix("dir64 = ") })

        // Shift the PE headers 0x40 bytes into their zero padding and write a Rich block before them.
        func u32(_ at: Int) -> Int { Int(binary[at]) | Int(binary[at + 1]) << 8 | Int(binary[at + 2]) << 16 | Int(binary[at + 3]) << 24 }
        func le(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        let pe = u32(0x3c), sectionCount = Int(binary[pe + 6]) | Int(binary[pe + 7]) << 8
        let optionalSize = Int(binary[pe + 20]) | Int(binary[pe + 21]) << 8
        let end = pe + 24 + optionalSize + sectionCount * 40
        let paddingIsZero = binary[end..<end + 0x80].allSatisfy { $0 == 0 }
        try #require(paddingIsZero)
        let headers = binary[pe..<end]
        let key: UInt32 = 0x1234_5678, richAt = 0x80
        var rich = le(0x536e_6144 ^ key) + le(key) + le(key) + le(key)
        rich += le((0x0104 << 16 | 30_000) ^ key) + le(7 ^ key)
        rich += Array("Rich".utf8) + le(key)
        binary.replaceSubrange(pe..<end + 0x80, with: [UInt8](repeating: 0, count: end + 0x80 - pe))
        binary.replaceSubrange(richAt..<richAt + rich.count, with: rich)
        let moved = richAt + 0x40
        binary.replaceSubrange(moved..<moved + headers.count, with: headers)
        binary.replaceSubrange(0x3c..<0x40, with: le(UInt32(moved)))
        let patched = try await inspect("m.dll", binary)
        #expect(!patched.incomplete)
        #expect(rows(patched, "richHeader") == ["key = 0x12345678", "product=260 build=30000 count=7"])
        #expect(rows(patched, "resources") == resources)
    }

    @Test func malformedVersionAndRelocations() {
        #expect(PEVersionInfo.rows(Data([0x40, 0, 0, 0, 0, 0, 0x41, 0])) == (["versionInfo = unrecognized"], true))
        // One good block (page 0x1000, one dir64 entry plus padding), then a block whose size overruns the table.
        let good: [UInt8] = [0, 0x10, 0, 0, 12, 0, 0, 0, 0x08, 0xA0, 0, 0]
        let bad: [UInt8] = [0, 0x20, 0, 0, 0x40, 0, 0, 0]
        let decoded = PEVersionInfo.relocations(Data(good + bad))
        #expect(decoded.incomplete)
        #expect(decoded.rows == ["blocks = 1", "entries = 2", "pages = 0x1000...0x1000", "absolute = 1", "dir64 = 1", "table = malformed at=0xc"])
    }

    @Test func rejectsNonPE() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "fake.dll")
        try Data("MZ".utf8 + [UInt8](repeating: 0, count: 100)).write(to: url)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(url) }
    }
}
