import CryptoKit
import Foundation
import Testing
@testable import BuiltinTools

struct ArtifactInspectionTests {
    private func temporary(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
    }

    @Test func legacyReferences() throws {
        let old = #"{"format":"ZIP","groups":[{"key":"members","rows":["a","a"]}],"incomplete":true}"#
        let report = try JSONDecoder().decode(ArtifactInspection.self, from: Data(old.utf8))
        #expect(report.sourceName == nil)
        let data = try JSONEncoder().encode(report)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["references"] as? [String] == ["#/groups/0"])
        #expect(object["scope"] as? String == "archiveListing")
        #expect(object["limitations"] as? [String] == ["partialReport", "memberContentsNotInspected"])
        #expect(try JSONDecoder().decode(ArtifactInspection.self, from: data).groups.first?.rows == ["a", "a"])
    }

    @Test func importedREA() throws {
        let file = temporary("json")
        defer { try? FileManager.default.removeItem(at: file) }
        let record = #"{"evidence_id":"e1","analysis_profile":null,"raw_result":{"private":"hidden"},"normalized_result":{"name":"demo"}}"#
        try Data(("{\"result\":{\"structuredContent\":" + record + "}}").utf8).write(to: file)
        guard case .artifact(let report) = try InspectionSnapshot.openReport(file) else {
            Issue.record("Expected an offline REA report")
            return
        }
        #expect(!report.incomplete)
        #expect(report.groups.first?.rows == ["evidence_id = e1"])
        let encoded = try JSONEncoder().encode(report)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("hidden"))
        try encoded.write(to: file)
        guard case .artifact(let reopened) = try InspectionSnapshot.openReport(file) else {
            Issue.record("Expected a standalone artifact")
            return
        }
        #expect(reopened.groupID(at: 1) == report.groupID(at: 1))
        let summary = #"{"summary":{"evidence_id":"s","normalized_result":{"parent_evidence_id":"e1"}}}"#
        let short = try ArtifactInspection.reaResponse(Data(summary.utf8))
        #expect(short.incomplete)
        #expect(short.groups.first?.rows.last == "parent_evidence_id = e1")
        let failure = #"{"isError":true,"content":[{"type":"text","text":"{\"error\":{\"message\":\"cancelled\"}}"}]}"#
        #expect(try ArtifactInspection.reaResponse(Data(failure.utf8)).groups.first?.rows == ["cancelled"])
        let invalid = #"{"evidence_id":"bad","normalized_result":{},"raw_result":null}"#
        #expect(throws: CocoaError.self) { try ArtifactInspection.reaResponse(Data(invalid.utf8)) }
    }

    /// Shortened replies captured from REA 7.1.0 on 2027-01-01; host paths and identity removed.
    @Test func capturedREACLIReplies() throws {
        let doctor = #"{"healthy":false,"environment_healthy":false,"availableProviders":[],"native_analysis":{"status":"blocked","available_providers":[],"blocking_checks":["node"],"unknown_providers":[],"target_support":"not_checked"},"providerInspections":[{"id":"ghidra","configured":false,"available":false,"providerVersion":null,"registrationEnvironment":{},"checks":[{"name":"configuration","detail":"GHIDRA_INSTALL_DIR is not set","ok":false,"code":"not_configured","classification":"missing_analysis_engine"}]},{"id":"ida","configured":false,"available":false,"providerVersion":null,"registrationEnvironment":{},"checks":[{"name":"registration","ok":false,"code":"not_configured","detail":"IDA MCP registration is not configured.","classification":"missing_analysis_engine"}]}],"checks":[{"name":"node","ok":false,"classification":"missing_dependency","detail":"26.10.0","remediation":"Install Node.js 22.x (>=22.23.4), 24.x (>=24.22.1), or 26.12.1+."},{"name":"host","ok":true,"classification":"healthy","detail":"27.3.1"}]}"#
        let readiness = try ArtifactInspection.reaResponse(Data(doctor.utf8))
        #expect(readiness.format == "REA doctor")
        #expect(!readiness.incomplete)
        #expect(readiness.groups.map(\.key) == ["readiness", "providers", "failed_checks"])
        #expect(readiness.groups[0].rows == ["healthy = false", "environment_healthy = false",
                                             "native_analysis = blocked", "blocking_checks = node"])
        #expect(readiness.groups[1].rows == ["ghidra available = false, configured = false, not_configured",
                                             "ida available = false, configured = false, not_configured"])
        #expect(readiness.groups[2].rows == ["node missing_dependency: Install Node.js 22.x (>=22.23.4), 24.x (>=24.22.1), or 26.12.1+."])
        #expect(throws: CocoaError.self) {
            try ArtifactInspection.reaResponse(Data(#"{"healthy":true,"providerInspections":[{"id":"ghidra"}]}"#.utf8))
        }

        let flat = #"{"error":"Analysis failed","code":"provider_unavailable","category":"unavailable","message":"The selected analysis provider is unavailable. Review the reported local diagnostics or run `rea doctor`, then retry.","retryable":true,"retry_class":"same_call","remediation":{"action":"Run `rea doctor`."},"details":{"operation":"read_binary_inventory_summary"}}"#
        let wrapped = #"{"ok":false,"error":"# + flat.replacingOccurrences(of: #""error":"Analysis failed","#, with: "") + #","meta":{"command":"analyze","duration":"108ms"}}"#
        for reply in [flat, wrapped] {
            let failure = try ArtifactInspection.reaResponse(Data(reply.utf8))
            #expect(failure.format == "REA error")
            #expect(failure.incomplete)
            #expect(failure.groups.first?.rows.prefix(2) == ["provider_unavailable",
                "The selected analysis provider is unavailable. Review the reported local diagnostics or run `rea doctor`, then retry."])
            #expect(failure.groups.last?.rows.contains("remediation.action = Run `rea doctor`.") == true)
        }

        let id = "ev_88ffa47ac23c95a0a2847bb6422264dac92ae956589bd238c10eb41770315110"
        let record = #"{"evidence_id":"\#(id)","evidence_format":2,"operation":"inspect_artifact","analysis_profile":null,"raw_result":null,"normalized_result":{"inspection_id":"i","limitations":[]}}"#
        let full = #"{"ok":true,"data":\#(record),"meta":{"command":"inspect-artifact","duration":"96ms"}}"#
        let plain = try ArtifactInspection.reaResponse(Data(record.utf8))
        let enveloped = try ArtifactInspection.reaResponse(Data(full.utf8))
        #expect(enveloped.format == plain.format)
        #expect(enveloped.groups.map(\.rows) == plain.groups.map(\.rows))
        #expect(enveloped.groups.first?.rows.first == "evidence_id = " + id)
    }

    @Test func savedREAResource() throws {
        let file = temporary("json")
        defer { try? FileManager.default.removeItem(at: file) }
        let record = #"{"evidence_id":"ev_demo","analysis_profile":{},"raw_result":"private","normalized_result":{"name":"demo"}}"#
        func reply(_ uri: String, count: Int = 1, text: String = record) throws -> Data {
            let resource = ["uri": uri, "text": text]
            return try JSONSerialization.data(withJSONObject: ["result": ["contents": Array(repeating: resource, count: count)]])
        }
        let uri = "rea://evidence/ev_demo"
        try reply(uri).write(to: file)
        guard case .artifact(let report) = try InspectionSnapshot.openReport(file) else {
            Issue.record("Expected resource Evidence")
            return
        }
        let direct = try ArtifactInspection.reaResponse(Data(record.utf8))
        #expect(!report.incomplete)
        #expect(report.groupID(at: 1) == direct.groupID(at: 1))
        let saved = try JSONEncoder().encode(report)
        #expect(!String(decoding: saved, as: UTF8.self).contains("private"))
        let reopened = try JSONDecoder().decode(ArtifactInspection.self, from: saved)
        #expect(reopened.groups.first?.rows == ["evidence_id = ev_demo"])
        for bad in try [reply("rea://evidence/other"), reply("file:///ev_demo"), reply(uri, count: 2),
                        reply(uri, text: #"{"evidence_id":"ev_demo","normalized_result":{}}"#)] {
            #expect(throws: CocoaError.self) { try ArtifactInspection.reaResponse(bad) }
        }
    }

    @Test func offlineEvidenceBundle() throws {
        let file = temporary("json")
        defer { try? FileManager.default.removeItem(at: file) }
        func entry(_ digit: String, _ normalized: Any) -> [String: Any] {
            ["evidence_format": 2, "evidence_id": "ev_" + String(repeating: digit, count: 64),
             "operation": "inspect", "raw_result": "private", "analysis_profile": NSNull(),
             "normalized_result": normalized]
        }
        func bundle(_ records: [[String: Any]], revision: Int = 2) throws -> Data {
            var object: [String: Any] = ["evidence_format": revision, "records": records]
            for key in ["artifacts", "providers", "environments", "scenarios", "captures", "unknowns"] {
                object[key] = []
            }
            return try JSONSerialization.data(withJSONObject: object)
        }
        let first = entry("a", ["ok": true]), second = entry("b", [1, 2])
        try bundle([first, second]).write(to: file)
        guard case .artifact(let report) = try InspectionSnapshot.openReport(file) else {
            Issue.record("Expected an offline bundle")
            return
        }
        #expect(report.format == "REA Evidence bundle")
        #expect(!report.incomplete)
        #expect(report.groups.map(\.key) == ["records", "records[0].normalized_result", "records[1].normalized_result"])
        let saved = try JSONEncoder().encode(report)
        #expect(!String(decoding: saved, as: UTF8.self).contains("private"))
        let reopened = try JSONDecoder().decode(ArtifactInspection.self, from: saved)
        #expect(reopened.groupID(at: 2) == report.groupID(at: 2))
        #expect(reopened.limitations == ["evidenceIntegrityUnverified", "normalizedResultsOnly"])
        let paged = try bundle([first, entry("b", ["coverage": ["next_offset": 1]])])
        #expect(try ArtifactInspection.reaResponse(paged).incomplete)
        let excessive = try bundle(Array(repeating: first, count: 5001))
        #expect(throws: CocoaError(.fileReadTooLarge)) { try ArtifactInspection.reaResponse(excessive) }
        for bad in try [bundle([first, first]), bundle([first], revision: 3), bundle([entry("z", 1)]),
                        bundle([first, [:]])] {
            #expect(throws: CocoaError.self) { try ArtifactInspection.reaResponse(bad) }
        }
        let large = try bundle([entry("a", Array(0..<4997)), second])
        let clipped = try ArtifactInspection.reaResponse(large)
        #expect(clipped.incomplete)
        #expect(clipped.groups.dropFirst().reduce(0) { $0 + $1.rows.count } == 5000)
        for scalar in ["null", "true", "42", #""value""#] {
            let json = #"{"evidence_id":"e","normalized_result":\#(scalar),"raw_result":null,"analysis_profile":null}"#
            let item = try ArtifactInspection.reaResponse(Data(json.utf8))
            #expect(item.groups.last?.rows == [scalar])
        }
    }

    @Test func offlinePageCoverageAndRecovery() throws {
        for (next, partial) in [("0", true), ("12", true), ("null", false)] {
            let json = #"{"evidence_id":"e","normalized_result":{"coverage":{"next_offset":\#(next)}},"raw_result":null,"analysis_profile":null}"#
            let report = try ArtifactInspection.reaResponse(Data(json.utf8))
            #expect(report.incomplete == partial)
        }
        let error = #"{"error":{"message":"timeout","retry_class":"unknown_outcome","remediation":{"action":"inspect","path":"private"}}}"#
        let report = try ArtifactInspection.reaResponse(Data(error.utf8))
        #expect(report.groups.last?.rows == ["retry_class = unknown_outcome", "remediation.action = inspect"])
    }

    @Test func savedEvidence() throws {
        let json = #"{"format":"tar","groups":[{"key":"members","rows":["a","bc"]}],"incomplete":true,"scope":"custom","limitations":["unknown"],"groupIDs":["forged"]}"#
        let report = try JSONDecoder().decode(ArtifactInspection.self, from: Data(json.utf8))
        let saved = try JSONEncoder().encode(report)
        let reopened = try JSONDecoder().decode(ArtifactInspection.self, from: saved)
        #expect(reopened.scope == "custom")
        #expect(reopened.limitations == ["partialReport", "memberContentsNotInspected", "unknown"])
        #expect(reopened.groupID(at: 0) == report.groupID(at: 0))
        #expect(reopened.groupID(at: 0) != "forged")
        let other = ArtifactInspection(format: "tar", groups: [.init(key: "members", rows: ["ab", "c"]),
                                                               report.groups[0]], incomplete: false)
        #expect(other.groupID(at: 1) == reopened.groupID(at: 0))
        #expect(other.groupID(at: 0) != reopened.groupID(at: 0))
    }

    @Test func crashAndReport() async throws {
        let file = temporary("ips"), saved = temporary("json")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: saved)
        }
        let body = """
        {"procName":"Demo","faultingThread":0,"exception":{"type":"EXC_BAD_ACCESS"},
         "threads":[{"frames":[{"imageIndex":0,"imageOffset":16,"symbol":"main"}]}],
         "usedImages":[{"name":"Demo","arch":"arm64","path":"/private/example"}]}
        """
        for prefix in ["", "{\"bug_type\":\"309\"}\n"] {
            try Data((prefix + body).utf8).write(to: file)
            let report = try await ArtifactInspection.inspect(file)
            #expect(report.groups.last?.key == "threads[0] · triggered")
            #expect(report.groups.first?.rows.contains("inferredCategory = memoryAccess") == true)
            #expect(report.groups.last?.rows.first == "#0  [0] main + 0x10")
            let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
            #expect(!encoded.contains("/private/example"))
            #expect(!encoded.contains(file.deletingLastPathComponent().path))
            let json = """
            {"id":"\(UUID())","date":"2026-12-31T12:00:00Z","name":"Demo","artifact":\(encoded)}
            """
            try Data(json.utf8).write(to: saved)
            #expect(try InspectionSnapshot.read(saved).artifact?.sourceName == file.lastPathComponent)
            #expect(try InspectionSnapshot.read(saved).artifact?.groups.last?.rows == report.groups.last?.rows)
        }
        let frames = Array(repeating: "{}", count: 2049).joined(separator: ",")
        try Data("{\"threads\":[{\"frames\":[\(frames)]}]}".utf8).write(to: file)
        let limited = try await ArtifactInspection.inspect(file)
        #expect(limited.incomplete)
        #expect(limited.groups.first { $0.key == "coverage" }?.rows.contains("frames = 2048/2049") == true)
        #expect(limited.groups.last?.rows.count == 2048)
    }

    @Test func crashCoverage() async throws {
        let file = temporary("ips")
        defer { try? FileManager.default.removeItem(at: file) }
        let body = """
        {"faultingThread":9,"threads":[{"frames":[{"imageIndex":-1},{"imageIndex":0,"imageOffset":1}]}],
         "usedImages":[{"base":18446744073709551615,"size":1}]}
        """
        try Data(body.utf8).write(to: file)
        let report = try await ArtifactInspection.inspect(file)
        let rows = try #require(report.groups.first { $0.key == "coverage" }?.rows)
        #expect(rows.contains("shownFrames.unresolvedImage = 1"))
        #expect(rows.contains("shownFrames.outsideImage = 1"))
        #expect(rows.contains("shownFrames.addressOverflow = 1"))
        #expect(rows.contains("invalidFaultingThread = 9"))
    }

    @Test func privacy() async throws {
        let file = temporary("xcprivacy")
        defer { try? FileManager.default.removeItem(at: file) }
        let plist: [String: Any] = ["NSPrivacyTracking": false, "NSPrivacyAccessedAPITypes":
            [["NSPrivacyAccessedAPIType":"NSPrivacyAccessedAPICategoryUserDefaults","NSPrivacyAccessedAPITypeReasons":["CA92.1"]]]]
        for format in [PropertyListSerialization.PropertyListFormat.binary, .xml] {
            try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0).write(to: file)
            let report = try await ArtifactInspection.inspect(file)
            #expect(report.groups.first?.rows == ["[0] false"])
            #expect(report.groups.last?.rows.first?.contains("CA92.1") == true)
        }
        let result = try await InspectArtifactTool().call(.object(["path": .string(file.path)]))
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any])
        #expect(object["sourceName"] as? String == file.lastPathComponent)
        #expect(object["references"] as? [String] == ["#/groups/0", "#/groups/1"])
        #expect(MacAppTools.all.contains { $0.spec.name == "app_artifact" && $0.spec.risk == .external })
    }

    @Test(arguments: ["jar", "tar", "tgz", "ar"])
    func archive(ext: String) async throws {
        let dir = temporary("dir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Demo." + ext)
        try Data("test".utf8).write(to: dir.appending(path: "example.txt"))
        let args = ext == "ar" ? ["ar", "-rcS", url.path, "example.txt"] :
            ["tar", "--format", ext == "jar" ? "zip" : "ustar", ext == "tgz" ? "-czf" : "-cf", url.path, "example.txt"]
        let result = try await ProcessRunner.run("/usr/bin/env", args, in: dir, environment: ["COPYFILE_DISABLE":"1","PATH":"/usr/bin:/bin"])
        try #require(result.status == 0, "\(result.output)")
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.groups.first?.rows.contains(where: { $0.hasSuffix("example.txt") }) == true)
        if ext == "jar" {
            #expect(report.groups.last?.key == "centralDirectory")
            #expect(report.groups.last?.rows.first?.contains("bytes=4 ") == true)
        }
    }

    @Test func wheelRecordUnicodeDelimiters() throws {
        let rows = try WheelRecord.parse("\"\u{301}name\",,3\r\n\"a\r\nb\",,4\rnext,,5")
        #expect(rows.map(\.path) == ["\u{301}name", "a\r\nb", "next"])
        #expect(throws: CocoaError.self) { try WheelRecord.parse("\"name\"\u{301},,3") }
    }

    @Test func wheelRecordChecks() async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "demo-1.dist-info")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("Name: demo\n".utf8).write(to: directory.appending(path: "METADATA"))
        for path in ["a,b", "wrong", "size"] { try Data("abc".utf8).write(to: root.appending(path: path)) }
        let hash = "sha256=ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0"
        let lines = ["\"a,b\",\(hash),3", "wrong,sha256=bad,3", "size,\(hash),2", "absent,,",
                     "size,,", "demo-1.dist-info/RECORD,,"]
        try Data(lines.joined(separator: "\r\n").utf8).write(to: directory.appending(path: "RECORD"))
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "demo.whl", directory.lastPathComponent,
                                                                "a,b", "wrong", "size"], in: root)
        try #require(zip.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: "demo.whl"))
        #expect(report.incomplete)
        #expect(report.limitations.contains("wheelPublisherUnverified"))
        let group = try #require(report.groups.first { $0.key == "wheelRecord" })
        #expect(group.rows == ["membersWithoutRow = 1", "matched \"a,b\"", "digestMismatch \"wrong\"",
                               "sizeMismatch \"size\"", "missingMember \"absent\"", "duplicateRow \"size\"",
                               "self \"demo-1.dist-info/RECORD\""])
        let quoted = try WheelRecord.parse("\"dir/\"\"a\"\"\nb\",,0\n")
        #expect(quoted.first?.path == "dir/\"a\"\nb")
        for bad in ["\"open,,", "a,b", "a,b,-1", "a,b,2,d", String(repeating: "a,,\n", count: 5001)] {
            #expect(throws: CocoaError.self) { try WheelRecord.parse(bad) }
        }
    }

    @Test(arguments: ["METADATA", "WHEEL", "entry_points.txt"])
    func wheelMetadataSizeMismatch(leaf: String) async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "demo.dist-info")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (header, key) = switch leaf {
        case "WHEEL": ("Wheel-Version: 1.0", "wheelBuild")
        case "entry_points.txt": ("[console_scripts]\ndemo=demo:main", "wheelEntryPoints")
        default: ("Name: demo", "packageMetadata")
        }
        let body = header + "\n\n#" + String(repeating: "a", count: 180)
        try Data(body.utf8).write(to: folder.appending(path: leaf))
        var paths = ["demo.dist-info/" + leaf]
        if leaf != "METADATA" {
            try Data("Name: demo\n".utf8).write(to: folder.appending(path: "METADATA"))
            paths.append("demo.dist-info/METADATA")
        }
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-q", "demo.whl"] + paths, in: root)
        try #require(zip.status == 0)
        let url = root.appending(path: "demo.whl")
        let valid = try await ArtifactInspection.inspect(url)
        #expect(valid.groups.contains { $0.key == key })
        var data = try Data(contentsOf: url)
        let central = try #require(data.range(of: Data([0x50, 0x4b, 1, 2]))).lowerBound
        // Both headers agree, but the deflated payload is one byte shorter.
        data[22] += 1
        data[central + 24] += 1
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.incomplete)
        #expect(!report.groups.contains { $0.key == key })
        #expect(report.groups.contains { $0.key == "centralDirectory" })
        if leaf != "METADATA" {
            #expect(report.groups.contains { $0.key == "packageMetadata" })
        }
    }

    @Test func wheelDeclarations() async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "demo-1.dist-info")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let contents = [
            "METADATA": "Name: demo\nVersion: 1\nProvides-Extra: dev\nLicense-File: COPYING\n",
            "WHEEL": "Wheel-Version: 1.0\r\nRoot-Is-Purelib: true\r\nTag: py2-none-any\r\nTag: py3-none-any\r\n",
            "entry_points.txt": "# tools\n[console_scripts]\ndemo = demo.cli:main\n[gui_scripts]\napp=demo.gui:run\n"
        ]
        for (name, body) in contents { try Data(body.utf8).write(to: directory.appending(path: name)) }
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "demo.whl", directory.lastPathComponent], in: root)
        try #require(zip.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: "demo.whl"))
        #expect(!report.incomplete)
        #expect(report.groups.first { $0.key == "packageMetadata" }?.rows.contains("Provides-Extra: dev") == true)
        let tags = try #require(report.groups.first { $0.key == "wheelBuild" })
        #expect(Array(tags.rows.suffix(2)) == ["Tag: py2-none-any", "Tag: py3-none-any"])
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        let entry = try #require(saved.groups.first { $0.key == "wheelEntryPoints" })
        #expect(Array(entry.rows.dropFirst()) == ["[console_scripts] demo = demo.cli:main", "[gui_scripts] app = demo.gui:run"])
        for bad in ["missing=group", "[group]\nname=", "[group]\n" + String(repeating: "a=b\n", count: 5001)] {
            #expect(throws: CocoaError.self) { try PackageMetadata.wheelFields(bad, entryPoints: true) }
        }
    }

    @Test func gnuArchiveNames() async throws {
        let url = temporary("ar")
        defer { try? FileManager.default.removeItem(at: url) }
        func member(_ name: String, _ body: String) -> String {
            func field(_ value: String, _ width: Int) -> String {
                value.padding(toLength: width, withPad: " ", startingAt: 0)
            }
            let header = field(name, 16) + field("0", 12) + field("0", 6) + field("0", 6)
            return header + field("100644", 8) + field(String(body.utf8.count), 10) + "`\n" + body
                + (body.utf8.count % 2 == 1 ? "\n" : "")
        }
        let first = "каталог-very-long-object-name.o/\n"
        let second = "another-long-object-name.o/\n"
        let prefix = "!<arch>\n" + member("//", first + second)
        let reference = "/" + String(first.utf8.count)
        let valid = prefix + member(reference, "abc") + member("/0", "x") + member(reference, "y")
        func read(_ archive: String) throws -> [String] {
            try Data(archive.utf8).write(to: url)
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try ARInventory.read(file, debian: false).rows
        }
        // macOS tar rejects embedded slashes in GNU name tables. Exercise those directly.
        let nested = try read(valid.replacingOccurrences(of: "каталог-", with: "каталог/"))
        #expect(nested[2].contains("каталог/very-long-object-name.o"))
        let rows = try read(valid)
        #expect(rows.count == 4)
        #expect(rows[1].contains("offset=\(prefix.utf8.count + 60) bytes=3"))
        #expect(rows[2].contains("каталог-very-long-object-name.o"))
        #expect(rows.filter { $0.contains("another-long-object-name.o") }.count == 2)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.groups.first { $0.key == "arHeaders" }?.rows == rows)
        let reopened = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(reopened.groups.last?.rows == rows)
        for malformed in ["!<arch>\n" + member("/0", ""), prefix + member("/1", ""),
                          prefix + member("/999999", ""), prefix + member("//", first),
                          "!<arch>\n" + member("//", "bad\n") + member("/0", ""),
                          "!<arch>\n" + member("//", String(repeating: "a", count: 4097) + "/\n") + member("/0", "")] {
            #expect(throws: CocoaError.self) { try read(malformed) }
        }
    }

    @Test func debianEnvelope() async throws {
        let url = temporary("deb")
        defer { try? FileManager.default.removeItem(at: url) }
        func member(_ name: String, _ body: String) -> String {
            func field(_ value: String, _ width: Int) -> String {
                value.padding(toLength: width, withPad: " ", startingAt: 0)
            }
            let start = field(name + "/", 16) + field("0", 12) + field("0", 6) + field("0", 6)
            return start + field("100644", 8) + field(String(body.utf8.count), 10) + "`\n" + body
                + (body.utf8.count % 2 == 1 ? "\n" : "")
        }
        let control = member("control.tar.gz", "abc")
        let fixture = "!<arch>\n" + member("debian-binary", "2.0\n") + control + member("data.tar.xz", "data")
        try Data(fixture.utf8).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.incomplete)
        #expect(report.groups.last?.rows.contains("control = control.tar.gz") == true)
        #expect(report.groups.first { $0.key == "arHeaders" }?.rows.last?.contains("offset=196 bytes=4") == true)
        let json = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(ArtifactInspection.self, from: json).groups.last?.rows == report.groups.last?.rows)
        try Data((fixture + control).utf8).write(to: url)
        let ambiguous = try await ArtifactInspection.inspect(url)
        #expect(ambiguous.incomplete)
        #expect(!ambiguous.groups.contains { $0.key == "packageMetadata" })
    }

    @Test(arguments: ["ips", "xcprivacy", "jar"])
    func malformed(ext: String) async throws {
        let file = temporary(ext)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("invalid".utf8).write(to: file)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(file) }
    }
}

extension ArtifactInspectionTests {
    @Test func crashAddressesAndRegisters() async throws {
        let file = temporary("ips")
        defer { try? FileManager.default.removeItem(at: file) }
        let body = """
        {"threads":[{"threadState":{"x":[{"value":18446744073709551615}],"rosetta":{"tmp0":{"value":15}}},
        "frames":[{"imageIndex":0,"imageOffset":96,"symbolLocation":8},{"imageIndex":1,"imageOffset":2}]}],
        "usedImages":[{"base":4096},{"base":18446744073709551615}],"termination":{"byProc":"Demo","byPid":42}}
        """
        try Data(body.utf8).write(to: file)
        let report = try await ArtifactInspection.inspect(file)
        let rows = report.groups.flatMap(\.rows)
        #expect(rows.contains("byPid = 42"))
        #expect(rows.contains("rosetta.tmp0 = 15 · 0xf"))
        #expect(rows.contains("x0 = 18446744073709551615 · 0xffffffffffffffff"))
        #expect(rows.contains("#0  [0] ? + 0x60 · symbol+8 · 0x1060"))
        #expect(rows.contains("#1  [1] ? + 0x2"))
        try Data(("{\"bug_type\":\"288\"}\n" + body).utf8).write(to: file)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(file) }
    }

    @Test func profileMetadata() throws {
        let plist: [String: Any] = ["UUID": UUID().uuidString, "ExpirationDate": Date(),
                                    "Entitlements": ["get-task-allow": false], "ProvisionedDevices": ["private-id"]]
        let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let profile = try ArtifactInspection.profileContents(bytes, signer: "Example")
        let rows = profile.groups.flatMap(\.rows)
        #expect(rows.contains("ProvisionedDevices.count = 1"))
        #expect(rows.contains("get-task-allow = false"))
        #expect(!rows.joined().contains("private-id"))
        #expect(throws: (any Error).self) { try ArtifactInspection.provisioning(Data("invalid".utf8)) }
    }
}

extension ArtifactInspectionTests {
    @Test func nestedPrivacy() throws {
        let root = temporary("app").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Contents/Frameworks/Demo.framework/Versions/A/Resources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["NSPrivacyTracking": true], format: .xml, options: 0)
        try data.write(to: folder.appending(path: "PrivacyInfo.xcprivacy"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Contents/Alias"), withDestinationURL: folder)
        let scan = BundlePrivacy.local(root)
        #expect(scan.rows == ["Contents/Frameworks/Demo.framework/Versions/A/Resources/PrivacyInfo.xcprivacy", "NSPrivacyTracking [0] true"])
        #expect(!scan.incomplete)
        try Data().write(to: root.appending(path: "Contents/PrivacyInfo.xcprivacy"))
        let partial = BundlePrivacy.local(root)
        #expect(partial.incomplete)
        #expect(partial.rows == scan.rows)
    }

    @Test func ambiguousDeclarations() async throws {
        let prefix = "Payload/Demo.app/"
        let listing = ["PrivacyInfo.xcprivacy", "PrivacyInfo.xcprivacy", "../PrivacyInfo.xcprivacy", "*/PrivacyInfo.xcprivacy"]
            .map { prefix + $0 }.joined(separator: "\n")
        let scan = try await BundlePrivacy.archive(temporary("ipa"), listing: listing, prefix: prefix)
        #expect(scan.rows.isEmpty)
        #expect(scan.incomplete)
    }

    @Test func crashCategories() {
        #expect(ArtifactInspection.crashCategory(type: "EXC_CRASH", signal: "SIGABRT", termination: "DYLD") == "dynamicLoader")
        #expect(ArtifactInspection.crashCategory(type: nil, signal: "SIGKILL", termination: nil) == "killed")
        #expect(ArtifactInspection.crashCategory(type: nil, signal: nil, termination: nil) == "unknown")
    }
}

extension ArtifactInspectionTests {
    @Test func embeddedProfileBoundaries() async throws {
        let root = temporary("app")
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let profile = contents.appending(path: "embedded.provisionprofile")
        let invalid = root.appending(path: "invalid")
        try Data("invalid".utf8).write(to: invalid)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: invalid)
        await #expect(throws: CocoaError(.fileReadNoPermission)) {
            try await ArtifactInspection.embeddedProfile(in: root)
        }
        let folder = root.appending(path: "Payload/Demo.app")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "Info.plist"))
        try Data("invalid".utf8).write(to: folder.appending(path: "embedded.mobileprovision"))
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "Demo.ipa", "Payload"], in: root)
        try #require(zip.status == 0)
        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await ArtifactInspection.embeddedProfile(in: root.appending(path: "Demo.ipa"))
        }
    }
}

extension ArtifactInspectionTests {
    @Test func duplicateZIPNames() throws {
        var entry = Data(repeating: 0, count: 46)
        entry.replaceSubrange(0..<4, with: [0x50, 0x4b, 1, 2])
        entry[28] = 1
        entry.append(65)
        var second = entry
        second[24] = 9
        let rows = try #require(ZIPInventory.entries(entry + second, count: 2)).rows
        #expect(rows.count == 2)
        #expect(rows[0].hasPrefix("#1 bytes=0 "))
        #expect(rows[1].hasPrefix("#2 bytes=9 "))
        #expect(ZIPInventory.entries(entry, count: 2) == nil)
        entry[28] = 255
        #expect(ZIPInventory.entries(entry, count: 1) == nil)
    }
}

extension ArtifactInspectionTests {
    @Test(arguments: ["jar", "war", "ear", "whl", "vsix", "nupkg", "hap", "hsp", "cap"])
    func packageFields(ext: String) async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let path: String, contents: String, expected: String
        switch ext {
        case "cap":
            path = "demo/javacard/Header.cap"
            contents = ""
            expected = "AID = A000000001"
        case "hap", "hsp":
            path = "module.json"
            contents = #"{"app":{"bundleName":"org.demo","versionCode":3},"module":{"name":"entry","requestPermissions":[{"name":"ohos.permission.CAMERA"}]}}"#
            expected = "permission = ohos.permission.CAMERA"
        case "whl":
            path = "demo.dist-info/METADATA"
            contents = "Name: Demo\nVersion: 1.0\nRequires-Dist: example\n\nName: ignored"
            expected = "Requires-Dist: example"
        case "vsix":
            path = "extension/package.json"
            contents = #"{"name":"demo","version":"1.0","extensionDependencies":["pub.tool"],"dependencies":{"lib":"^2"},"scripts":{"postinstall":"ignored"}}"#
            expected = "name = demo"
        case "nupkg":
            path = "demo.nuspec"
            contents = #"<package><metadata><id>demo</id><version>1.0</version><dependencies><group targetFramework="net8.0"><dependency id="Lib" version="[1,2)"/></group></dependencies></metadata></package>"#
            expected = "id = demo"
        default:
            path = "META-INF/MANIFEST.MF"
            contents = "Manifest-Version: 1.0\r\nMain-Class: org.exa\r\n mple.Demo\r\n\r\nName: ignored"
            expected = "Main-Class: org.example.Demo"
        }
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = ext == "cap" ? Data([1, 0, 15, 0xDE, 0xCA, 0xFF, 0xED, 1, 2, 0, 0, 1, 5, 0xA0, 0, 0, 0, 1]) : Data(contents.utf8)
        try payload.write(to: file)
        let archive = "Demo." + ext
        let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", archive, path], in: root)
        try #require(result.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: archive))
        let rows = try #require(report.groups.first { $0.key == "packageMetadata" }?.rows)
        #expect(rows.contains(expected))
        if ext == "vsix" {
            #expect(rows.contains("extensionDependencies = pub.tool"))
            #expect(rows.contains("dependencies.lib = ^2"))
        }
        if ext == "nupkg" {
            #expect(Array(rows.suffix(2)) == ["targetFramework = net8.0", "  dependency = Lib [1,2)"])
        }
        #expect(!rows.joined().contains("ignored"))
        #expect(!report.incomplete)
        let json = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(ArtifactInspection.self, from: json).groups.contains { $0.rows == rows })
    }
}

extension ArtifactInspectionTests {
    @Test(arguments: ["cap", "zip"])
    func cardComponents(ext: String) async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "demo/javacard")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let header = Data([1, 0, 19, 0xDE, 0xCA, 0xFF, 0xED, 2, 2, 4, 0, 1, 5, 0xA0, 0, 0, 0, 1, 3, 97, 98, 99])
        try header.write(to: folder.appending(path: "Header.cap"))
        let other = root.appending(path: "demo/other/javacard")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: "Method.cap"))
        let applets = Data([3, 0, 17, 2, 5, 0xA0, 0, 0, 0, 2, 1, 2, 5, 0xA0, 0, 0, 0, 3, 0, 7])
        for damaged in [false, true] {
            var payload = applets
            if damaged { payload[12] = 16 }
            try payload.write(to: folder.appending(path: "Applet.cap"))
            let archive = (damaged ? "bad." : "good.") + ext
            let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", archive, "demo"], in: root)
            try #require(zip.status == 0)
            let report = try await ArtifactInspection.inspect(root.appending(path: archive))
            #expect(report.incomplete == damaged)
            let rows = try #require(report.groups.first { $0.key == "packageMetadata" }?.rows)
            #expect(rows.contains("package_name = abc"))
            #expect(rows.contains("component_count = 2"))
            let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
            let statuses = try #require(saved.groups.first { $0.key == "cardComponents" }?.rows)
            #expect(statuses == ["Header.cap = parsed", damaged ? "Applet.cap = unreadable" : "Applet.cap = parsed"])
            let entries = saved.groups.first { $0.key == "applets" }?.rows
            if damaged {
                #expect(entries == nil)
            } else {
                #expect(entries == ["applet AID = A000000002 install_method_offset = 258",
                                    "applet AID = A000000003 install_method_offset = 7"])
                #expect(saved.groups.contains { $0.key == "centralDirectory" && $0.rows.contains {
                    $0.contains(" bytes=20 ") && $0.contains("demo/javacard/Applet.cap")
                } })
            }
        }
    }

    @Test func harmonyAppPack() async throws {
        let root = temporary("app")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(!ArtifactInspection.isAppPackCandidate(root))
        await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(root) }
        let pack = root.appending(path: "Demo.app")
        try Data("!<arch>\n".utf8).write(to: pack)
        await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(pack) }
        try FileManager.default.removeItem(at: pack)
        try Data("{}".utf8).write(to: root.appending(path: "module.json"))
        for name in ["entry.hap", "shared.hsp"] {
            let child = try await ProcessRunner.run("/usr/bin/zip", ["-q", name, "module.json"], in: root)
            try #require(child.status == 0)
        }
        let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", "Demo.app", "entry.hap", "shared.hsp"], in: root)
        try #require(result.status == 0)
        #expect(ArtifactInspection.isAppPackCandidate(pack))
        let report = try await ArtifactInspection.inspect(pack)
        #expect(report.format == "ZIP")
        #expect(!report.incomplete)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        let rows = try #require(saved.groups.first { $0.key == "harmonyPaths" }?.rows)
        #expect(rows == ["package = App Pack", "modelHint = unknown", "child = entry.hap", "child = shared.hsp"])
    }

    @Test(arguments: ["hap", "hsp"])
    func harmonyLegacyManifest(ext: String) async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = """
        {"app":{"bundleName":"org.demo","version":{"name":"1.2","code":12}},
         "module":{"distro":{"moduleName":"entry","moduleType":"entry"},
                   "abilities":[{"name":"Main"}],"reqPermissions":[{"name":"ohos.permission.CAMERA"}]}}
        """
        try Data(config.utf8).write(to: root.appending(path: "config.json"))
        let archive = "Demo." + ext
        let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", archive, "config.json"], in: root)
        try #require(result.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: archive))
        #expect(!report.incomplete)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        let rows = try #require(saved.groups.first { $0.key == "packageMetadata" }?.rows)
        #expect(rows == ["config.json", "bundleName = org.demo", "module = entry", "versionName = 1.2",
                         "versionCode = 12", "type = entry", "ability = Main", "permission = ohos.permission.CAMERA"])
        let stage = #"{"app":{"bundleName":"stage"},"module":{"name":"modern"}}"#
        try Data(stage.utf8).write(to: root.appending(path: "module.json"))
        let update = try await ProcessRunner.run("/usr/bin/zip", ["-q", archive, "module.json"], in: root)
        try #require(update.status == 0)
        let mixed = try await ArtifactInspection.inspect(root.appending(path: archive))
        #expect(mixed.groups.contains { $0.key == "packageMetadata" && $0.rows.contains("module = modern") })
        await #expect(throws: CocoaError.self) {
            try await PackageMetadata.read(root.appending(path: archive), members: ["config.json", "config.json"], directory: nil)
        }
        #expect(throws: Error.self) { try PackageMetadata.harmonyModule(Data(stage.utf8), legacy: true) }
    }

    @Test func harmonyPathHints() {
        let rows = PackageMetadata.harmonyPaths("hap", members: [
            "config.json", "other/module.json", "assets/demo/resources/icon.png", "ets/modules.abc",
            "libs/arm64/libflutter.so", "libs/arm64/notlibunity.so", "test.har", "other.app"
        ])
        #expect(rows.contains("modelHint = FA"))
        #expect(rows.contains("resource = assets/demo/resources/icon.png"))
        #expect(rows.contains("runtimeHint = flutter"))
        #expect(rows.contains("runtimeHint = ark"))
        #expect(!rows.contains("runtimeHint = unity"))
        #expect(!rows.contains { $0.hasPrefix("child = ") })
    }

    @Test func malformedExtensionMetadata() async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "extension/package.json"
        try FileManager.default.createDirectory(at: root.appending(path: "extension"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: root.appending(path: path))
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-q", "Demo.vsix", path], in: root)
        try #require(zip.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: "Demo.vsix"))
        #expect(report.incomplete)
        #expect(report.groups.first?.rows.first?.hasSuffix(path) == true)
        #expect(!report.groups.contains { $0.key == "packageMetadata" })
    }
}

extension ArtifactInspectionTests {
    @Test func debianControlArchive() async throws {
        let dir = temporary("dir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = "Package: demo\nVersion: 1.0\nArchitecture: all\nDepends: one,\n two\nDescription: Demo\n ignored\n"
        try Data(text.utf8).write(to: dir.appending(path: "control"))
        try Data("2.0\n".utf8).write(to: dir.appending(path: "debian-binary"))
        for archive in ["control.tar.gz", "data.tar.gz"] {
            let tar = try await ProcessRunner.run("/usr/bin/tar", ["-czf", archive, "./control"],
                                                  in: dir, environment: ["COPYFILE_DISABLE": "1"])
            try #require(tar.status == 0)
        }
        let ar = try await ProcessRunner.run("/usr/bin/ar", ["-rcS", "demo.deb", "debian-binary", "control.tar.gz", "data.tar.gz"], in: dir)
        try #require(ar.status == 0)
        let url = dir.appending(path: "demo.deb")
        let result = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let report = try JSONDecoder().decode(ArtifactInspection.self, from: Data(result.content.utf8))
        #expect(!report.incomplete)
        let rows = try #require(report.groups.first { $0.key == "debianControl" }?.rows)
        #expect(rows == ["Package = demo", "Version = 1.0", "Architecture = all", "Depends = one, two", "Description = Demo"])
        let duplicate = try await ProcessRunner.run("/usr/bin/tar", ["-cf", "duplicate.tar", "control", "./control"],
                                                    in: dir, environment: ["COPYFILE_DISABLE": "1"])
        try #require(duplicate.status == 0)
        let data = try Data(contentsOf: dir.appending(path: "duplicate.tar"))
        await #expect(throws: CocoaError.self) { try await ARInventory.controlFields(data) }
    }
}

extension ArtifactInspectionTests {
    @Test func zip64Metadata() throws {
        func le(_ value: UInt64, _ width: Int) -> Data {
            Data((0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        var entry = le(0x02014b50, 4) + Data(count: 16) + le(UInt64.max, 8)
        entry += le(1, 2) + le(20, 2) + Data(count: 14) + Data("a".utf8)
        entry += le(1, 2) + le(16, 2) + le(5_000_000_000, 8) + le(4_500_000_000, 8)
        let size = UInt64(entry.count)
        var record = le(0x06064b50, 4) + le(44, 8) + Data(count: 12)
        record += le(1, 8) + le(1, 8) + le(size, 8) + le(0, 8)
        record += le(0x07064b50, 4) + le(0, 4) + le(size, 8) + le(1, 4)
        record += le(0x06054b50, 4) + le(0, 4) + Data(repeating: 255, count: 12) + le(0, 2)
        let rows = try #require(try ZIPInventory.directory(entry + record)).rows
        #expect(rows.first?.contains("bytes=5000000000 compressed=4500000000") == true)
        var corrupt = record
        corrupt.replaceSubrange(48..<56, with: le(UInt64.max, 8))
        #expect(try ZIPInventory.directory(entry + corrupt) == nil)
        entry[49] = 8
        #expect(try ZIPInventory.directory(entry + record) == nil)
    }

    @Test func zipDirectoryLimits() throws {
        var entry = Data(count: 46)
        entry.replaceSubrange(0..<4, with: [0x50, 0x4b, 1, 2])
        entry[28] = 1
        entry.append(65)
        var data = Data()
        for _ in 0..<5000 { data += entry }
        let exact = try #require(ZIPInventory.entries(data, count: 5000))
        #expect(exact.complete)
        let larger = try #require(ZIPInventory.entries(data + entry, count: 5001))
        #expect(!larger.complete)
        #expect(larger.entries.count == 5000)
        #expect(larger.count == 5001)
    }

    @Test func literalZIPMemberPaths() {
        for path in ["", "a\rb", "a\nb", "a\r\nb", "a*\u{301}", "?\u{301}", "-\u{301}a",
                     "a/../\u{301}b", "/\u{301}b", "a//b", "a/.", "a\\b", "a\0b"] {
            #expect(!ZIPInventory.isLiteralMemberPath(path))
        }
        for path in ["a/\u{301}b", "cafe\u{301}/file", "demo.dist-info/RECORD"] {
            #expect(ZIPInventory.isLiteralMemberPath(path))
        }
    }

    @Test func zipListingOrder() throws {
        let first = ZIPInventory.Entry(path: "a", bytes: 1, row: "first")
        let second = ZIPInventory.Entry(path: "a", bytes: 2, row: "second")
        let other = ZIPInventory.Entry(path: "café", bytes: 3, row: "other")
        let directory = ZIPInventory.Directory(entries: [first, second, other], count: 3)
        let listing = try #require(directory.inListingOrder(["café", "a", "a"]))
        #expect(listing.map(\.bytes) == [3, 1, 2])
        #expect(directory.rows == ["first", "second", "other"])
        #expect(directory.inListingOrder(["cafe\u{301}", "a", "a"]) == nil)
        #expect(directory.inListingOrder(["a", "a", "a"]) == nil)
    }

    @Test(arguments: [false, true])
    func nestedZIPInventory(reordered: Bool) async throws {
        let root = temporary("dir")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("test".utf8).write(to: root.appending(path: "child.txt"))
        try Data("broken".utf8).write(to: root.appending(path: "bad.zip"))
        for args in [["inner.jar", "child.txt"], ["outer.zip", "inner.jar", "bad.zip"]] {
            let result = try await ProcessRunner.run("/usr/bin/zip", ["-q"] + args, in: root)
            try #require(result.status == 0)
        }
        let url = root.appending(path: "outer.zip")
        let directory = try #require(try ZIPInventory.directory(Data(contentsOf: url)))
        let inner = try #require(directory.entries.first)
        #expect(inner.matches("inner.jar"))
        let wrong = ZIPInventory.Entry(path: inner.path, bytes: inner.bytes + 1, row: inner.row)
        await #expect(throws: CocoaError.self) { try await wrong.read(from: url, timeout: .seconds(5)) }
        let composed = ZIPInventory.Entry(path: "café.jar", bytes: 0, row: "")
        #expect(!composed.matches("cafe\u{301}.jar"))
        if reordered {
            let data = try Data(contentsOf: url)
            let signature = Data([0x50, 0x4b, 1, 2])
            let second = try #require(data.range(of: signature, options: .backwards)).lowerBound
            let first = try #require(data.range(of: signature, options: .backwards, in: 0..<second)).lowerBound
            let end = try #require(data.range(of: Data([0x50, 0x4b, 5, 6]), options: .backwards)).lowerBound
            var swapped = Data(data[..<first])
            swapped.append(data[second..<end])
            swapped.append(data[first..<second])
            swapped.append(data[end...])
            try swapped.write(to: url)
        }
        let result = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let report = try JSONDecoder().decode(ArtifactInspection.self, from: Data(result.content.utf8))
        let rows = try #require(report.groups.first { $0.key == "nestedArchives" }?.rows)
        #expect(rows.count == 2)
        #expect(rows.first == "#1 \"inner.jar\" entries=1")
        #expect(rows.last?.contains("child.txt") == true)
        #expect(report.incomplete)
    }
}

extension ArtifactInspectionTests {
    @Test func invalidPackageHeaders() {
        let truncated = Data([1, 0, 10, 0xDE, 0xCA, 0xFF, 0xED, 1, 2, 0, 0, 1, 16])
        #expect(throws: Error.self) { try PackageMetadata.cardHeader(truncated) }
        #expect(throws: Error.self) { try PackageMetadata.harmonyModule(Data("{}".utf8)) }
    }
}

extension ArtifactInspectionTests {
    @Test(arguments: ["tar", "tgz"])
    func ociLayout(ext: String) async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let layout = Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8)
        let digest = String(repeating: "a", count: 64)
        let index = Data(#"{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:\#(digest)","size":43,"platform":{"os":"linux","architecture":"arm64"},"annotations":{"org.opencontainers.image.ref.name":"demo"}}]}"#.utf8)
        try layout.write(to: root.appending(path: "oci-layout"))
        try index.write(to: root.appending(path: "index.json"))
        let archive = "demo." + ext
        let prefix = ext == "tar" ? "./" : ""
        let result = try await ProcessRunner.run("/usr/bin/tar", [ext == "tar" ? "-cf" : "-czf", archive,
            prefix + "oci-layout", prefix + "index.json"], in: root)
        try #require(result.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: archive))
        #expect(!report.incomplete)
        let saved = try JSONEncoder().encode(report)
        let restored = try JSONDecoder().decode(ArtifactInspection.self, from: saved)
        let rows = try #require(restored.groups.first { $0.key == "packageMetadata" }?.rows)
        #expect(rows.last?.contains("bytes=43 linux/arm64 ref=\"demo\"") == true)
        #expect(throws: Error.self) { try OCIIndex.rows(layout: layout, index: Data("{}".utf8)) }
        let empty = Data(#"{"schemaVersion":2,"manifests":[]}"#.utf8)
        #expect(try OCIIndex.rows(layout: layout, index: empty).last == "manifests = 0")
    }
}

extension ArtifactInspectionTests {
    @Test func jarMainClass() async throws {
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = "META-INF/MANIFEST.MF", path = "demo/Main.class"
        for folder in ["META-INF", "demo"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let header = "Manifest-Version: 1.0\r\nMain-Class: demo.Ma\r\n in\r\n\r\n"
        try Data(header.utf8).write(to: root.appending(path: manifest))
        var bytes: [UInt8] = [202, 254, 186, 190, 0, 0, 0, 52, 0, 8]
        for name in ["demo/Main", "java/lang/Object", "main", "([Ljava/lang/String;)V", "Code"] {
            bytes += [1, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        }
        bytes += [7, 0, 1, 7, 0, 2, 0, 33, 0, 6, 0, 7, 0, 0, 0, 0, 0, 1]
        bytes += [0, 9, 0, 3, 0, 4, 0, 1, 0, 5, 0, 0, 0, 13, 0, 0, 0, 1, 0, 0, 0, 1]
        bytes += [177, 0, 0, 0, 0, 0, 0]
        for archive in ["valid.jar", "mismatch.jar", "broken.jar"] {
            if archive == "mismatch.jar" { bytes[13] = 88 }
            if archive == "broken.jar" { bytes[13] = 100; bytes.removeLast() }
            try Data(bytes).write(to: root.appending(path: path))
            let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", archive, manifest, path], in: root)
            try #require(result.status == 0)
            let report = try await ArtifactInspection.inspect(root.appending(path: archive))
            #expect(report.groups.contains { $0.key == "packageMetadata" })
            let main = report.groups.first { $0.key == "jarMainClass" }
            if archive == "valid.jar" {
                #expect(!report.incomplete)
                #expect(main?.rows.contains("method main ([Ljava/lang/String;)V") == true)
                #expect(main?.rows.contains("  0 return") == true)
                #expect(report.limitations == ["baseMainClassOnly"])
                let data = try JSONEncoder().encode(report)
                let saved = try JSONDecoder().decode(ArtifactInspection.self, from: data)
                #expect(saved.groups.last?.rows == main?.rows)
                #expect(saved.limitations == report.limitations)
            } else {
                #expect(report.incomplete)
                #expect(main == nil)
            }
        }
    }

    @Test func jvmMethod() async throws {
        let file = temporary("class")
        defer { try? FileManager.default.removeItem(at: file) }
        var bytes: [UInt8] = [202, 254, 186, 190, 0, 0, 0, 52, 0, 8]
        for name in ["Demo", "java/lang/Object", "sum", "(II)I", "Code"] {
            bytes += [1, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        }
        bytes += [7, 0, 1, 7, 0, 2, 0, 33, 0, 6, 0, 7, 0, 0, 0, 0, 0, 1]
        bytes += [0, 9, 0, 3, 0, 4, 0, 1, 0, 5, 0, 0, 0, 16, 0, 2, 0, 2, 0, 0, 0, 4]
        bytes += [26, 27, 96, 172, 0, 0, 0, 0, 0, 0]
        try Data(bytes).write(to: file)
        let report = try await ArtifactInspection.inspect(file)
        #expect(!report.incomplete)
        let saved = try JSONEncoder().encode(report)
        let restored = try JSONDecoder().decode(ArtifactInspection.self, from: saved)
        #expect(restored.groups.first?.rows.contains("  2 iadd") == true)
        #expect(restored.groups.first?.rows.contains("  return (local0 + local1);") == true)
        bytes[bytes.count - 10] = 255
        var unsupported = JVMClass(Data(bytes))
        #expect(try unsupported.inspect().incomplete)
        for length in bytes.indices {
            var reader = JVMClass(Data(bytes.prefix(length)))
            #expect(throws: Error.self) { try reader.inspect() }
        }
    }

    @Test func armUnaryAndDivision() {
        func decode(_ instruction: String) -> String? {
            AppMachO.Symbol.translate("_demo:\n10 " + instruction + "\n14 ret", name: "_demo", address: 16)
        }
        #expect(decode("neg w0, w1")?.contains("0U - arg1") == true)
        #expect(decode("mvn x0, x2")?.contains("~arg2") == true)
        #expect(decode("udiv x0, x1, x2")?.contains("arg2 == 0 ? 0 : arg1 / arg2") == true)
        #expect(decode("udiv w0, w1, wzr")?.contains("v0 = 0;") == true)
        #expect(decode("udiv w0, x1, w2") == nil)
    }
}

extension ArtifactInspectionTests {
    @Test func jvmReferences() throws {
        var bytes: [UInt8] = [202, 254, 186, 190, 0, 0, 0, 52, 0, 10]
        for name in ["Demo", "java/lang/Object", "<init>", "()V", "Code"] {
            bytes += [1, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        }
        bytes += [7, 0, 1, 7, 0, 2, 12, 0, 3, 0, 4, 10, 0, 7, 0, 8]
        let poolEnd = bytes.count
        bytes += [0, 33, 0, 6, 0, 7, 0, 0, 0, 0, 0, 1]
        bytes += [0, 1, 0, 3, 0, 4, 0, 1, 0, 5, 0, 0, 0, 17, 0, 1, 0, 1, 0, 0, 0, 5]
        bytes += [42, 183, 0, 9, 177, 0, 0, 0, 0, 0, 0]
        var reader = JVMClass(Data(bytes))
        let report = try reader.inspect()
        #expect(report.groups.first?.rows.contains("  1 invokespecial #9 java/lang/Object.<init> ()V") == true)
        var constant = bytes
        constant[9] = 11
        constant.insert(contentsOf: [3, 255, 255, 255, 254], at: poolEnd)
        constant[constant.count - 20] = 20 // Code attribute length
        constant[constant.count - 12] = 8 // bytecode length
        constant.insert(contentsOf: [18, 10, 87], at: constant.count - 7)
        var literal = JVMClass(Data(constant))
        #expect(try literal.inspect().groups.first?.rows.contains("  4 ldc #10 -2") == true)
        constant[constant.count - 9] = 9
        var wrongKind = JVMClass(Data(constant))
        #expect(throws: Error.self) { try wrongKind.inspect() }
        bytes[bytes.count - 8] = 8
        var invalid = JVMClass(Data(bytes))
        #expect(throws: Error.self) { try invalid.inspect() }
    }

    @Test func jvmBootstrapAndFrames() throws {
        let bootstrapType = "(Ljava/lang/invoke/MethodHandles$Lookup;Ljava/lang/String;"
            + "Ljava/lang/invoke/MethodType;Ljava/lang/String;[Ljava/lang/Object;)Ljava/lang/invoke/CallSite;"
        var bytes: [UInt8] = [202, 254, 186, 190, 0, 0, 0, 55, 0, 21]
        for name in ["Demo", "java/lang/Object", "text", "(I)Ljava/lang/String;", "Code",
                     "BootstrapMethods", "java/lang/invoke/StringConcatFactory", "makeConcatWithConstants",
                     bootstrapType, "value=\u{1}", "StackMapTable"] {
            bytes += [1, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        }
        bytes += [7, 0, 1, 7, 0, 2, 7, 0, 7] // classes 12–14
        bytes += [12, 0, 8, 0, 9, 10, 0, 14, 0, 15, 15, 6, 0, 16] // factory handle 17
        bytes += [12, 0, 3, 0, 4, 18, 0, 0, 0, 18, 8, 0, 10] // dynamic call 19, recipe 20
        bytes += [0, 33, 0, 12, 0, 13, 0, 0, 0, 0, 0, 1]
        bytes += [0, 9, 0, 3, 0, 4, 0, 1, 0, 5, 0, 0, 0, 28, 0, 1, 0, 1, 0, 0, 0, 7]
        bytes += [26, 186, 0, 19, 0, 0, 176, 0, 0, 0, 1, 0, 11, 0, 0, 0, 3, 0, 1, 0]
        let classStart = bytes.count
        bytes += [0, 1, 0, 6, 0, 0, 0, 8, 0, 1, 0, 17, 0, 1, 0, 20]
        var reader = JVMClass(Data(bytes))
        let report = try reader.inspect()
        let rows = try #require(report.groups.first?.rows)
        #expect(rows.contains("  frame 0 same"))
        #expect(rows.contains("  1 invokedynamic #19 bootstrap#0 text(I)Ljava/lang/String;"))
        #expect(rows.contains("bootstrap#0 #17 handle kind=6 #16 java/lang/invoke/StringConcatFactory.makeConcatWithConstants " + bootstrapType))
        #expect(rows.contains { $0.hasPrefix("  argument 0 #20 \"value=") })
        for (offset, value) in [(-1, 2), (-1, 128), (11, 16), (15, 19), (7, 7)] {
            var damaged = bytes
            damaged[classStart + offset] = UInt8(value)
            var invalid = JVMClass(Data(damaged))
            #expect(throws: Error.self) { try invalid.inspect() }
        }
        var missing = JVMClass(Data(bytes.prefix(classStart) + [0, 0]))
        #expect(throws: Error.self) { try missing.inspect() }
    }

    @Test func jvmWideAndInvocationOperands() throws {
        let bytes: [UInt8] = [196, 132, 1, 0, 255, 254, 185, 0, 5, 1, 0, 186, 0, 6, 0, 0, 177]
        let result = try JVMClass.decode(bytes[...], limit: 4)
        #expect(result.rows == ["  0 wide iinc 256 -2", "  6 invokeinterface #5 1",
                                "  11 invokedynamic #6", "  16 return"])
        #expect(throws: Error.self) { try JVMClass.decode(bytes[...], limit: 4, boundaries: [2]) }
        for bad: [UInt8] in [[196, 0], [196, 21, 0], [185, 0, 1, 0, 0], [186, 0, 1, 0, 1],
                            [188, 12], [197, 0, 1, 0], [182, 0], [180, 0, 0]] {
            #expect(throws: Error.self) { try JVMClass.decode(bad[...], limit: 4) }
        }
    }

    @Test func jvmStringsAndBranches() throws {
        let encoded: ArraySlice<UInt8> = [65, 192, 128, 237, 160, 189, 237, 184, 128]
        #expect(try JVMClass.modifiedUTF8(encoded) == "A\0😀")
        for bad: [UInt8] in [[0], [192, 129], [224, 128, 128], [226, 130], [194, 65], [240, 159, 152, 128]] {
            #expect(throws: Error.self) { try JVMClass.modifiedUTF8(bad[...]) }
        }
        let bytes: [UInt8] = [255, 3, 153, 0, 8, 200, 255, 255, 255, 252, 172]
        let result = try JVMClass.decode(bytes.dropFirst(), limit: 4)
        #expect(result.rows == ["  0 iconst_0", "  1 ifeq 9", "  4 goto_w 0", "  9 ireturn"])
        #expect(result.expression == nil && !result.incomplete)
        for bad: [UInt8] in [[167, 0, 1], [167, 0, 3], [200, 0, 0, 0], [167, 255, 255]] {
            #expect(throws: Error.self) { try JVMClass.decode(bad[...], limit: 4) }
        }
    }

    @Test func jvmSwitches() throws {
        let table: [UInt8] = [3, 170, 0, 0, 0, 0, 0, 19, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 19, 177]
        #expect(try JVMClass.decode(table[...], limit: 3).rows[1] == "  1 tableswitch default:20 -1:20")
        var lookup: [UInt8] = [171, 0, 0, 0, 0, 0, 0, 28, 0, 0, 0, 2,
                               0, 0, 0, 1, 0, 0, 0, 28, 0, 0, 0, 2, 0, 0, 0, 28, 177]
        #expect(try JVMClass.decode(lookup[...], limit: 2).rows[0] == "  0 lookupswitch default:28 1:28 2:28")
        lookup[23] = 1
        #expect(throws: Error.self) { try JVMClass.decode(lookup[...], limit: 2) }
        #expect(throws: Error.self) { try JVMClass.decode([170, 0], limit: 2) }
    }

    @Test func jvmOperands() throws {
        let code: [UInt8] = [21, 4, 16, 255, 96, 17, 255, 254, 104, 172]
        let result = try JVMClass.decode(code[...], limit: 6)
        #expect(result.expression == "((local4 + -1) * -2)")
        #expect(result.rows.last == "  9 ireturn")
        #expect(throws: Error.self) { try JVMClass.decode(code[...], limit: 5) }
        #expect(throws: Error.self) { try JVMClass.decode([17, 1], limit: 5) }
        #expect(try JVMClass.decode([96, 172], limit: 5).expression == nil)
    }

    @Test func ociLayerModes() {
        let listing = "drwxr-xr-t  0 root wheel 0 folder/\nlrwxrwxrwx  0 root wheel 0 a link -> target\n-rwsr-S---  0 root wheel 4 file"
        #expect(OCIIndex.layerModes(listing, count: 3) == ["drwxr-xr-t", "lrwxrwxrwx", "-rwsr-S---"])
        #expect(OCIIndex.layerModes(listing, count: 2) == nil)
        #expect(OCIIndex.layerModes("-rwxjunk-- file", count: 1) == nil)
        #expect(OCIIndex.layerModes("-rw", count: 1) == nil)
    }

    @Test func ociWhiteouts() {
        let old = OCIIndex.LayerEntry(layer: 1, mode: "-rw-------", target: nil)
        let new = OCIIndex.LayerEntry(layer: 2, mode: "-rwxr-x---", target: nil)
        let directory = OCIIndex.LayerEntry(layer: 2, mode: "drwxr-xr-x", target: nil)
        var paths = ["etc/old": old, "etc/sub/file": old, "bin/a": old, "bin/ab": old, "dir/file": old, "changed": old]
        let names: [Substring] = ["./etc/new", "etc/.wh..wh..opq", "bin/.wh.a", "dir", "bin", "changed"]
        #expect(OCIIndex.applyLayer(names, entries: [new, new, new, new, directory, new], to: &paths))
        #expect(paths == ["etc/new": new, "bin/ab": old, "dir": new, "bin": directory, "changed": new])
        #expect(!OCIIndex.applyLayer(["../outside"], entries: [new], to: &paths))
        #expect(!OCIIndex.applyLayer(["missing"], entries: [], to: &paths))
        #expect(OCIIndex.applyLayer(["fresh", ".wh..wh..opq"], entries: [new, new], to: &paths))
        #expect(paths == ["fresh": new])
    }

    @Test func ociHardLinkHistory() {
        let file = OCIIndex.LayerEntry(layer: 1, mode: "-", target: nil, member: "./file")
        let alias = OCIIndex.LayerEntry(layer: 1, mode: "h", target: "file")
        let chain = OCIIndex.LayerEntry(layer: 1, mode: "h", target: "./alias")
        let replacement = OCIIndex.LayerEntry(layer: 2, mode: "-", target: nil, member: "file")
        var files: [String: OCIIndex.LayerEntry] = [:]
        #expect(OCIIndex.applyLayer(["./file", "alias", "chain"], entries: [file, alias, chain], to: &files))
        #expect(OCIIndex.resolve("chain", in: files) == "file")
        #expect(OCIIndex.applyLayer(["file", ".wh.alias"], entries: [replacement, replacement], to: &files))
        #expect(files["chain"]?.contentSource == file.contentSource)
        #expect(files["file"]?.contentSource != files["chain"]?.contentSource)
        #expect(OCIIndex.resolve("chain", in: files) == nil)
        #expect(OCIIndex.applyLayer([".wh.file"], entries: [replacement], to: &files))
        #expect(files["chain"]?.contentSource == file.contentSource)
    }

    @Test func ociResolution() {
        func link(_ target: String) -> OCIIndex.LayerEntry {
            .init(layer: 1, mode: "l", target: target)
        }
        let files = ["a": link("/dir/b"), "dir/b": link("../file"), "cycle": link("cycle"),
                     "escape": link("../file"), "missing": link("/unknown"),
                     "file": .init(layer: 2, mode: "-", target: nil),
                     "old": .init(layer: 1, mode: "h", target: "file")]
        #expect(OCIIndex.resolve("a", in: files) == "file")
        for path in ["cycle", "escape", "missing", "old"] {
            #expect(OCIIndex.resolve(path, in: files) == nil)
        }
    }

    @Test func ociLinkTargets() {
        #expect(OCIIndex.linkTarget("... a link -> ../a file", path: "a link", symbolic: true) == "../a file")
        #expect(OCIIndex.linkTarget("... b link to a", path: "b", symbolic: false) == "a")
        #expect(OCIIndex.linkTarget("... b -> c -> d", path: "b", symbolic: true) == nil)
        #expect(OCIIndex.linkTarget("... other -> c", path: "b", symbolic: true) == nil)
    }

    @Test(arguments: ["absent", "valid", "layer", "config", "malformed", "nested", "dockerList", "badIndex", "deep", "overlay", "hardlink"])
    func ociLayer(scenario: String) async throws {
        let tamper = scenario == "layer"
        let root = temporary("dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "blobs/sha256")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: root.appending(path: "hello.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: root.appending(path: "hello.txt").path)
        let hardLink = scenario == "hardlink"
        var names = ["hello.txt"]
        if hardLink {
            try FileManager.default.linkItem(at: root.appending(path: "hello.txt"), to: root.appending(path: "alias"))
            names.append("alias")
        }
        let layer = try await ProcessRunner.run("/usr/bin/tar", ["-cf", "layer.tar"] + names, in: root)
        try #require(layer.status == 0)
        func store(_ data: Data, type: String, corrupt: Bool) throws -> String {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            var payload = data
            if corrupt { payload[0] ^= 1 }
            try payload.write(to: folder.appending(path: hash))
            return #"{"mediaType":"application/vnd.oci.image.\#(type)","digest":"sha256:\#(hash)","size":\#(data.count)}"#
        }
        let entry = try store(Data(contentsOf: root.appending(path: "layer.tar")), type: "layer.v1.tar", corrupt: tamper)
        let image = """
        {"os":"linux","architecture":"arm64","variant":"v8",
         "config":{"User":"1000","WorkingDir":"/srv","Env":["TOKEN=private-value"]}}
        """
        var extra = ""
        if scenario != "absent" {
            let payload = Data((scenario == "malformed" ? "{}" : image).utf8)
            let config = try store(payload, type: "config.v1+json", corrupt: scenario == "config")
            extra = #","config":\#(config)"#
        }
        var layers = entry
        if hardLink {
            try Data().write(to: root.appending(path: ".wh.hello.txt"))
            let upper = try await ProcessRunner.run("/usr/bin/tar", ["-cf", "upper.tar", ".wh.hello.txt"], in: root)
            try #require(upper.status == 0)
            layers += "," + (try store(Data(contentsOf: root.appending(path: "upper.tar")), type: "layer.v1.tar", corrupt: false))
        }
        if scenario == "overlay" {
            try FileManager.default.createSymbolicLink(atPath: root.appending(path: "current").path, withDestinationPath: "hello.txt")
            let upper = try await ProcessRunner.run("/usr/bin/tar", ["-cf", "upper.tar", "current"], in: root)
            try #require(upper.status == 0)
            layers += "," + (try store(Data(contentsOf: root.appending(path: "upper.tar")), type: "layer.v1.tar", corrupt: false))
        }
        let manifest = Data(#"{"schemaVersion":2,"layers":[\#(layers)]\#(extra)}"#.utf8)
        let descriptor = try store(manifest, type: "manifest.v1+json", corrupt: false)
        var entries = descriptor
        let depth = switch scenario {
        case "deep": 17
        case "nested": 2
        case "badIndex", "dockerList": 1
        default: 0
        }
        for _ in 0..<depth {
            let index = Data(#"{"schemaVersion":2,"manifests":[\#(entries)]}"#.utf8)
            entries = try store(index, type: "index.v1+json", corrupt: scenario == "badIndex")
        }
        if scenario == "dockerList" {
            entries = entries.replacingOccurrences(of: "application/vnd.oci.image.index.v1+json",
                                                   with: "application/vnd.docker.distribution.manifest.list.v2+json")
        }
        if scenario == "badIndex" { entries += "," + descriptor }
        try Data(#"{"schemaVersion":2,"manifests":[\#(entries)]}"#.utf8).write(to: root.appending(path: "index.json"))
        try Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8).write(to: root.appending(path: "oci-layout"))
        let archive = try await ProcessRunner.run("/usr/bin/tar", ["-cf", "image.tar", "oci-layout", "index.json", "blobs"], in: root)
        try #require(archive.status == 0)
        let report = try await ArtifactInspection.inspect(root.appending(path: "image.tar"))
        let invalidConfig = scenario == "config" || scenario == "malformed"
        let partial = tamper || invalidConfig || scenario == "badIndex" || scenario == "deep"
        #expect(report.incomplete == partial)
        let encoded = try JSONEncoder().encode(report)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-value"))
        let rows = try #require(report.groups.first { $0.key == "packageMetadata" }?.rows)
        if scenario != "deep" {
            let directory = try await ArtifactInspection.inspect(root)
            #expect(directory.format == "OCI")
            #expect(directory.incomplete == partial)
            #expect(directory.groups.first?.rows == rows)
            #expect(try JSONDecoder().decode(ArtifactInspection.self, from: encoded).ociFiles.isEmpty)
            if tamper {
                #expect(report.ociFiles.isEmpty)
                #expect(directory.ociFiles.isEmpty)
            } else if ["valid", "overlay", "hardlink"].contains(scenario) {
                let name = hardLink ? "alias" : (scenario == "overlay" ? "current" : "hello.txt")
                let archived = try #require(report.ociFiles.first { $0.path == name })
                let local = try #require(directory.ociFiles.first { $0.path == name })
                let archiveBytes = try await archived.read()
                let localBytes = try await local.read()
                #expect(archiveBytes == Data("sample".utf8))
                #expect(localBytes == archiveBytes)
                if scenario == "valid" {
                    let bytes = try Data(contentsOf: root.appending(path: "layer.tar"))
                    let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    let blob = folder.appending(path: hash)
                    try Data(repeating: 0, count: bytes.count).write(to: blob)
                    await #expect(throws: CocoaError.self) { try await local.read() }
                    try bytes.write(to: blob)
                }
            }
        }
        if scenario == "valid" {
            let blobs = root.appending(path: "blobs")
            let moved = root.appending(path: "original")
            try FileManager.default.moveItem(at: blobs, to: moved)
            try FileManager.default.createSymbolicLink(at: blobs, withDestinationURL: moved)
            let linked = try await ArtifactInspection.inspect(root)
            #expect(linked.incomplete)
            #expect(!linked.groups.flatMap(\.rows).contains { $0.contains("hello.txt") })
            let index = root.appending(path: "index.json")
            try FileManager.default.removeItem(at: index)
            try FileManager.default.createSymbolicLink(at: index, withDestinationURL: root.appending(path: "oci-layout"))
            await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(root) }
        }
        let indexes = rows.filter { $0.hasPrefix("index ") }
        if scenario == "deep" {
            #expect(indexes.count == 16)
            #expect(!rows.contains { $0.contains("hello.txt") })
            return
        }
        #expect(indexes.count == (scenario == "badIndex" ? 0 : depth))
        #expect(rows.contains { $0.contains("hello.txt") } == !tamper)
        #expect(rows.contains { $0.contains("layer 1 ") })
        #expect(rows.contains(scenario == "overlay" ? "  merged paths=2" : "  merged paths=1") == !tamper)
        #expect(rows.contains("    \"hello.txt\" mode=-rwxr-x--- layer=1") == (!tamper && !hardLink))
        let digest = SHA256.hash(data: Data("sample".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(rows.contains("    content \"hello.txt\" bytes=6 sha256=" + digest) == (!tamper && !hardLink))
        if hardLink {
            #expect(rows.contains("    content \"alias\" bytes=6 sha256=" + digest))
        }
        if scenario == "overlay" {
            #expect(rows.contains("    resolved \"current\" -> \"hello.txt\""))
            #expect(rows.contains { $0.contains("\"current\" mode=l") && $0.hasSuffix("target=\"hello.txt\" layer=2") })
        }
        #expect(rows.contains("    \"hello.txt\" mode=-rwxr-x---") == !tamper)
        #expect(try JSONDecoder().decode(ArtifactInspection.self, from: encoded).groups.first { $0.key == "packageMetadata" }?.rows == rows)
        let hasConfig = scenario != "absent" && !invalidConfig
        #expect(rows.contains { $0.contains("platform=\"linux/arm64/v8\"") } == hasConfig)
        if hasConfig {
            #expect(rows.contains("    user=\"1000\""))
            #expect(rows.contains("    workingDir=\"/srv\""))
            #expect(rows.contains("    environmentCount=1"))
        }
    }
}
