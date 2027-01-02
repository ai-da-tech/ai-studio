import AgentKit
import Foundation
import CryptoKit

/// Static observations only. Member names and crash image paths are never opened.
public struct ArtifactInspection: Codable, Sendable {
    public struct Group: Codable, Sendable {
        public let key: String
        public let rows: [String]
    }

    public static let extensions = MediaInventory.extensions + GPUAssetInspection.extensions + AssetHeaderInspection.extensions + OfflineImage.linuxExtensions + CaptureInventory.extensions + ["ex4", "ex5", "vi", "ctl", "llb", "pkg", "map", "nso", "nro", "img4", "im4p", "hunk", "lnk", "pf", "protoset", "desc", "jimage", "resources", "pef", "luac", "evtx", "vcd", "audit", "jsonl", "ndjson", "sqlite", "sqlite3", "db", "romfs", "psx", "ps-exe", "swf", "rcc", "pck", "exe", "dll", "sys", "x86_64", "arm64", "mca", "mcr", "pt", "pth", "pkl", "pickle", "gguf", "safetensors", "beam", "ips", "xcprivacy", "mobileprovision", "provisionprofile", "jar", "war", "ear", "zip", "vsix", "whl", "nupkg",
                                    "class", "cap", "hap", "hsp", "tar", "tgz", "unitypackage", "ar", "a", "deb", "so", "elf", "ko", "cubin", "hsaco", "evm", "rpa", "baml", "nettrace", "rom", "fd", "fv", "wasm"]
    /// macOS bundles also end in .app, but are directories.
    public static func isAppPackCandidate(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "app" &&
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    public let format: String
    public let groups: [Group]
    public let incomplete: Bool
    public private(set) var assetRegions: [GPUAssetRegion] = []
    public private(set) var ociFiles: [OCIFile] = []

    public private(set) var sourceName: String? = nil

    /// References are local to a saved report. Never use imported metadata to open a file.
    public func reference(forGroup index: Int) -> String { "#/groups/\(index)" }

    private var reportedScope: String?
    private var reportedLimitations: [String] = []

    public var scope: String {
        reportedScope ?? (["ZIP", "tar", "ar"].contains(format) ? "archiveListing" : "staticMetadata")
    }

    /// Content identity survives group reordering. References distinguish identical occurrences.
    public func groupID(at index: Int) -> String {
        let group = groups[index]
        var hash = SHA256()
        func append(_ value: String) {
            var length = UInt64(value.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(value.utf8))
        }
        append(format)
        append(group.key)
        for row in group.rows { append(row) }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private enum CodingKeys: String, CodingKey {
        case format, groups, incomplete, sourceName, scope, limitations, references, groupIDs
    }

    init(format: String, groups: [Group], incomplete: Bool, ociFiles: [OCIFile] = [], assetRegions: [GPUAssetRegion] = []) {
        self.assetRegions = assetRegions
        self.ociFiles = ociFiles
        self.format = format
        self.groups = groups
        self.incomplete = incomplete
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        groups = try values.decode([Group].self, forKey: .groups)
        incomplete = try values.decode(Bool.self, forKey: .incomplete)
        sourceName = try values.decodeIfPresent(String.self, forKey: .sourceName)
        reportedScope = try values.decodeIfPresent(String.self, forKey: .scope)
        reportedLimitations = try values.decodeIfPresent([String].self, forKey: .limitations) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(format, forKey: .format)
        try values.encode(groups, forKey: .groups)
        try values.encode(incomplete, forKey: .incomplete)
        try values.encodeIfPresent(sourceName, forKey: .sourceName)
        try values.encode(scope, forKey: .scope)
        try values.encode(groups.indices.map { groupID(at: $0) }, forKey: .groupIDs)
        try values.encode(limitations, forKey: .limitations)
        try values.encode(groups.indices.map { reference(forGroup: $0) }, forKey: .references)
    }

    public var limitations: [String] {
        let listing = ["ZIP", "tar", "ar"].contains(format)
        var limitations = incomplete ? ["partialReport"] : []
        let nested = groups.contains { $0.key == "nestedArchives" }
        if nested {
            limitations.append("nestedMetadataOnly")
        }
        if groups.contains(where: { $0.key == "wheelRecord" }) {
            limitations.append("wheelPublisherUnverified")
        }
        let hasMainClass = groups.contains { $0.key == "jarMainClass" }
        if listing && hasMainClass {
            limitations.append("baseMainClassOnly")
        }
        if listing && groups.contains(where: { $0.key == "jarModule" }) {
            limitations.append("baseModuleDescriptorOnly")
        } else if listing && !nested && !hasMainClass {
            limitations.append(groups.contains { $0.key == "packageMetadata" }
                ? "onlyPackageMetadataInspected" : "memberContentsNotInspected")
        }
        switch format {
        case "REA Evidence bundle":
            limitations += ["evidenceIntegrityUnverified", "normalizedResultsOnly"]
        case "Apple provisioning": limitations.append("signatureAndTrustUnverified")
        case "Apple Image4": limitations += ["manifestUnverified", "opaquePayload"]
        case "Windows Shell Link": limitations += ["targetNotResolved", "argumentsOmitted"]
        case "Windows Prefetch":
            limitations.append(groups.contains { $0.key == "runs" } ? "metadataOnly" : "compressedEnvelopeOnly")
        case "Amiga Hunk": limitations.append("relocationsNotApplied")
        case "Switch NSO", "Switch NRO": limitations.append("storedRangeExportOnly")
        case "Unity IL2CPP": limitations.append("tableRangesOnly")
        case "ELF": limitations += ["dependenciesNotResolved", "hardeningIndicatorsOnly"]
        default: break
        }
        var seen = Set(limitations)
        for value in reportedLimitations where seen.insert(value).inserted { limitations.append(value) }
        return limitations
    }

    public static func inspect(_ url: URL) async throws -> Self {
        var report = try await parse(url)
        report.sourceName = url.lastPathComponent
        return report
    }

    public static func embeddedProfile(in url: URL) async throws -> Self {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        if url.pathExtension.lowercased() == "app" {
            let root = url.resolvingSymlinksInPath().standardizedFileURL
            let file = root.appending(path: "Contents/embedded.provisionprofile")
            guard file.resolvingSymlinksInPath().path == file.path else { throw CocoaError(.fileReadNoPermission) }
            return try await inspect(file)
        }
        guard url.pathExtension.lowercased() == "ipa",
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let limit = 16 * 1024 * 1024
        let index = try await ProcessRunner.run("/usr/bin/unzip", ["-Z1", url.path], timeout: .seconds(15), limit: limit)
        guard index.status == 0, !index.timedOut, index.output.utf8.count < limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let package = try MobilePackage.inventory(index.output, android: false)
        let path = String(package.manifest.dropLast("Info.plist".count)) + "embedded.mobileprovision"
        guard !path.contains(where: { "*?[]\\\r\n".contains($0) }),
              index.output.split(separator: "\n").filter({ $0 == path }).count == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        let member = try await ProcessRunner.run("/usr/bin/unzip", ["-p", url.path, path],
            timeout: .seconds(10), limit: 8 * 1024 * 1024, retainData: true)
        guard member.status == 0, !member.timedOut, let data = member.completeData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var report = try provisioning(data)
        report.sourceName = "embedded.mobileprovision"
        return report
    }

    private static func parse(_ url: URL) async throws -> Self {
        let ext = url.pathExtension.lowercased()
        if url.isFileURL, ext != "app", try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            return try await OCIIndex.directory(url)
        }
        let il2cpp = url.lastPathComponent.lowercased() == "global-metadata.dat"
        let javaImage = ext == "jimage" || url.lastPathComponent == "modules"
        let tensorIndex = url.lastPathComponent.lowercased().hasSuffix(".safetensors.index.json")
        let baseName = url.lastPathComponent.lowercased()
        // Linux core dumps are named core, core.<pid> or *.core.
        let coreName = baseName == "core" || ext == "core" || (baseName.hasPrefix("core.") && !ext.isEmpty && ext.allSatisfy(\.isNumber))
        let elfByName = ext == "o" || baseName.contains(".so.") || coreName
        guard url.isFileURL, extensions.contains(ext) || ext == "app" || tensorIndex || javaImage || il2cpp || elfByName,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        if ["so", "elf", "ko", "cubin", "hsaco"].contains(ext) || elfByName { return try ELFLayout.inspect(file) }
        if ext == "ex4" || ext == "ex5" { return try OfflineImage(file).metaTrader(url) }
        if ["vi", "ctl", "llb"].contains(ext) { return try OfflineImage(file).labView(url) }
        if ext == "pkg" {
            guard let report = try OfflineImage(file).pythonArchive(url) else { throw CocoaError(.fileReadCorruptFile) }
            return report
        }
        if ext == "map" { return try DelphiMap.inspect(file) }
        if il2cpp { return try OfflineImage(file).il2cpp(url) }
        if ext == "nso" || ext == "nro" { return try OfflineImage(file).switchImage(url) }
        if ext == "img4" || ext == "im4p" { return try OfflineImage(file).image4(url) }
        if ext == "hunk" { return try OfflineImage(file).amiga(url) }
        if ext == "lnk" || ext == "pf" {
            let windows = try WindowsInventory(file)
            return try ext == "lnk" ? windows.shortcut() : windows.prefetch()
        }
        if ext == "protoset" || ext == "desc" { return try DescriptorInventory.inspect(file) }
        if javaImage { return try OfflineImage(file).javaImage() }
        if ext == "resources" { return try OfflineImage(file).dotNetResources() }
        if ext == "pef" { return try OfflineImage(file).pef(url) }
        if ext == "luac" { return try OfflineImage(file).lua(url) }
        if ext == "wasm" {
            let text = try WebAssembly.inspect(in: url)
            let rows = text.components(separatedBy: "\n")
            let layout = rows.first?.hasPrefix("Function bodies not decoded") == true
            return Self(format: "wasm", groups: [Group(key: layout ? "wasmLayout" : "wasmPseudocode", rows: rows)],
                        incomplete: layout && rows.contains { $0.contains("more names not shown") })
        }
        if ext == "evm" { return try EVMInspection.inspect(file) }
        if ext == "rpa" { return try RenPyArchive.inspect(file) }
        if ext == "nettrace" { return try NetTrace.inspect(file) }
        if ["rom", "fd", "fv"].contains(ext) {
            guard let report = try UEFIFirmware.inspect(file) else { throw CocoaError(.fileReadCorruptFile) }
            return report
        }
        if ext == "baml" { return try BAMLInspection.inspect(file) }
        if ext == "evtx" { return try OfflineImage(file).eventLog() }
        if ext == "vcd" { return try LogicInventory.inspect(file) }
        if ["audit", "jsonl", "ndjson"].contains(ext) { return try AuditInventory.inspect(file) }
        if CaptureInventory.extensions.contains(ext) {
            var capture = try CaptureInventory(file)
            return try capture.inspect()
        }
        if ["sqlite", "sqlite3", "db"].contains(ext) { return try OfflineImage(file).sqliteHeader(url) }
        if OfflineImage.linuxExtensions.contains(ext) { return try OfflineImage(file).linuxVolume(url) }
        if ["romfs", "psx", "ps-exe", "exe"].contains(ext) {
            let magic = try file.read(upToCount: 8)
            try file.seek(toOffset: 0)
            if magic == Data("PS-X EXE".utf8) { return try OfflineImage(file).playStation(url) }
            if ext == "romfs" { return try OfflineImage(file).romfs(url) }
            guard ext == "exe" else { throw CocoaError(.fileReadCorruptFile) }
        }
        if MediaInventory.extensions.contains(ext) {
            var inventory = try MediaInventory(file)
            return try inventory.inspect(url)
        }
        if AssetHeaderInspection.extensions.contains(ext) {
            return try AssetHeaderInspection.inspect(file, source: url, extension: ext)
        }
        if ext == "swf" { return try await SWFInspection.inspect(file) }
        if ext == "rcc" { return try QtResourceInspection.inspect(file, source: url) }
        if ["pck", "exe", "x86_64", "arm64"].contains(ext) {
            do {
                return try GodotPackInspection.inspect(file, source: url)
            } catch let error as CocoaError where ext != "pck" &&
                (error.code == .fileReadCorruptFile || error.code == .fileReadUnsupportedScheme) {
                if let report = try QtResourceInspection.embedded(file, source: url) { return report }
                if let report = try OfflineImage(file).pythonArchive(url) { return report }
                if let report = try DenoCompile.inspect(file) { return report }
                if ext != "exe", try ELFLayout.isELF(file) { return try ELFLayout.inspect(file) }
                if ext == "exe", try PELayout.isPE(file) { return try PELayout.inspect(file) }
                throw error
            }
        }
        if ext == "dll" || ext == "sys" { return try PELayout.inspect(file) }
        if ext == "mca" || ext == "mcr" { return try AnvilInspection.inspect(file, source: url) }
        if ext == "gguf" { return try GGUFInspection.inspect(file) }
        if tensorIndex || ext == "safetensors" {
            return try SafeTensorInspection.inspect(file, index: tensorIndex)
        }
        if GPUAssetInspection.extensions.contains(ext) { return try GPUAssetInspection.inspect(file, source: url) }
        if ["beam", "class", "ips", "xcprivacy", "mobileprovision", "provisionprofile"].contains(ext) {
            let limit = 8 * 1024 * 1024
            guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
                throw CocoaError(.fileReadTooLarge)
            }
            if ext == "beam" { return try await BEAMInspection.inspect(data) }
            if ext == "class" {
                var reader = JVMClass(data)
                return try reader.inspect()
            }
            if ext == "ips" { return try crash(data) }
            if ext == "xcprivacy" { return try privacy(data) }
            return try provisioning(data)
        }
        let header = try file.read(upToCount: 512) ?? Data()
        let torch = ["pt", "pth"].contains(ext)
        if ["pkl", "pickle"].contains(ext) || (torch && !header.starts(with: [80, 75, 3, 4])) {
            try file.seek(toOffset: 0)
            let limit = 8 * 1024 * 1024
            guard let payload = try file.read(upToCount: limit + 1), payload.count <= limit else {
                throw CocoaError(.fileReadTooLarge)
            }
            return try PickleInspection.inspect(payload)
        }
        let kind: String
        if header.starts(with: [80, 75, 3, 4]) || header.starts(with: [80, 75, 5, 6]) {
            kind = "ZIP"
        } else if header.starts(with: "!<arch>\n".utf8) {
            kind = "ar"
        } else if header.dropFirst(257).starts(with: "ustar".utf8) || header.starts(with: [31, 139]) {
            kind = "tar"
        } else { throw CocoaError(.fileReadCorruptFile) }
        let harmony = ["hap", "hsp", "app"].contains(ext)
        if ext == "app", kind != "ZIP" { throw CocoaError(.fileReadCorruptFile) }
        let listing = try await ProcessRunner.run("/usr/bin/tar", ["-tf", url.path],
                                                  timeout: .seconds(15), limit: 2_000_000, retainData: true)
        guard listing.status == 0, !listing.timedOut, let data = listing.completeData,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
        let members = text.split(separator: "\n")
        if torch {
            let candidates = members.filter { $0 == "data.pkl" || $0.hasSuffix("/data.pkl") }
            guard candidates.count == 1, let member = candidates.first else { throw CocoaError(.fileReadCorruptFile) }
            let prefix = String(member.dropLast("data.pkl".count)) + "data/"
            let storageCount = members.filter { $0.hasPrefix(prefix) && !$0.hasSuffix("/") }.count
            let directory = try? ZIPInventory.directory(file)
            let pickle = try await ZIPInventory.readMetadata(String(member), from: url, directory: directory)
            return try PickleInspection.inspect(pickle, format: "PyTorch ZIP", storageCount: storageCount)
        }
        let rows = members.prefix(5000).enumerated().map { "\($0.offset + 1)  \($0.element)" }
        var groups = [Group(key: "members", rows: rows)]
        var incomplete = members.count > rows.count
        var files: [OCIFile] = []
        if kind == "tar" {
            do {
                if let metadata = try await OCIIndex.read(url, members: members) {
                    files = metadata.files
                    groups.append(Group(key: "packageMetadata", rows: metadata.rows))
                    incomplete = incomplete || metadata.incomplete
                }
            } catch {
                try Task.checkCancellation()
                incomplete = true
            }
        }
        if kind == "ar" {
            do {
                let inventory = try ARInventory.read(file, debian: ext == "deb")
                groups.append(Group(key: "arHeaders", rows: inventory.rows))
                if let package = inventory.package {
                    groups.append(Group(key: "packageMetadata", rows: package))
                    guard let control = inventory.control else { throw CocoaError(.fileReadTooLarge) }
                    let fields = try await ARInventory.controlFields(control)
                    groups.append(Group(key: "debianControl", rows: fields))
                } else if ext == "deb" { incomplete = true }
            } catch {
                try Task.checkCancellation()
                incomplete = true
            }
        }
        if kind == "ZIP" {
            let directory = try? ZIPInventory.directory(file)
            if harmony {
                groups.append(Group(key: "harmonyPaths", rows: PackageMetadata.harmonyPaths(ext, members: members)))
            }
            do {
                if let metadata = try await PackageMetadata.read(url, members: members, directory: directory) {
                    groups.append(metadata)
                    if ext == "whl", let path = metadata.rows.first {
                        let prefix = String(path.dropLast("METADATA".count))
                        for (leaf, key) in [("WHEEL", "wheelBuild"), ("entry_points.txt", "wheelEntryPoints")] {
                            let sibling = prefix + leaf
                            guard let index = members.firstIndex(of: Substring(sibling)) else { continue }
                            do {
                                guard members.lastIndex(of: Substring(sibling)) == index else { throw CocoaError(.fileReadCorruptFile) }
                                let data = try await ZIPInventory.readMetadata(sibling, from: url, directory: directory)
                                guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                                let fields = try PackageMetadata.wheelFields(text, entryPoints: leaf == "entry_points.txt")
                                groups.append(Group(key: key, rows: [sibling] + fields))
                            } catch {
                                try Task.checkCancellation()
                                incomplete = true
                            }
                        }
                    }
                    if let header = metadata.rows.first, header.hasSuffix("javacard/Header.cap") {
                        let path = header.dropLast("Header.cap".count) + "Applet.cap"
                        let names = PackageMetadata.cardComponents(header: header, members: members)
                        let counts = Dictionary(grouping: names, by: { $0 }).mapValues { $0.count }
                        var appletStatus = "absent"
                        if counts["Applet.cap"] == 1 {
                            do {
                                let data = try await ZIPInventory.readMetadata(String(path), from: url, directory: directory)
                                groups.append(Group(key: "applets", rows: try PackageMetadata.cardApplets(data)))
                                appletStatus = "parsed"
                            } catch {
                                try Task.checkCancellation()
                                appletStatus = "unreadable"
                                incomplete = true
                            }
                        }
                        if counts.values.contains(where: { $0 > 1 }) || counts.count > 5000 { incomplete = true }
                        var statuses = ["Header.cap = parsed"]
                        if counts["Applet.cap"] == nil { statuses.append("Applet.cap = absent") }
                        for name in counts.keys.sorted().prefix(5000) where name != "Header.cap" {
                            let status = counts[name] != 1 ? "duplicate" : (name == "Applet.cap" ? appletStatus : "listed")
                            statuses.append(String(name) + " = " + status)
                        }
                        groups.append(Group(key: "cardComponents", rows: statuses))
                    }
                }
            } catch {
                try Task.checkCancellation()
                incomplete = true
            }
            if let directory {
                groups.append(Group(key: "centralDirectory", rows: directory.rows))
                if let entries = directory.inListingOrder(members) {
                    let nested = try await ZIPInventory.nested(url, members: members, entries: entries)
                    if !nested.rows.isEmpty { groups.append(Group(key: "nestedArchives", rows: nested.rows)) }
                    if nested.incomplete { incomplete = true }
                    if ext == "whl", let metadata = groups.first(where: { $0.key == "packageMetadata" })?.rows.first {
                        let path = String(metadata.dropLast("METADATA".count)) + "RECORD"
                        if members.contains(Substring(path)) {
                            do {
                                let result = try await WheelRecord.inspect(url, path: path, members: members, entries: entries)
                                groups.append(Group(key: "wheelRecord", rows: result.rows))
                                incomplete = incomplete || result.incomplete
                            } catch {
                                try Task.checkCancellation()
                                incomplete = true
                            }
                        }
                    }
                    if ext == "jar", let index = members.firstIndex(of: "module-info.class") {
                        do {
                            let path = "module-info.class"
                            guard members.lastIndex(of: "module-info.class") == index,
                                  entries[index].matches(path) else {
                                throw CocoaError(.fileReadCorruptFile)
                            }
                            let data = try await entries[index].read(from: url, timeout: .seconds(5))
                            var reader = JVMClass(data)
                            groups.append(Group(key: "jarModule", rows: try reader.moduleRows()))
                        } catch {
                            try Task.checkCancellation()
                            incomplete = true
                        }
                    }
                    if ext == "jar", let metadata = groups.first(where: { $0.key == "packageMetadata" }) {
                        do {
                            if let main = try await PackageMetadata.jarMainClass(
                                url, headers: metadata.rows, members: members, entries: entries
                            ), let group = main.groups.first {
                                groups.append(Group(key: "jarMainClass", rows: group.rows))
                                incomplete = incomplete || main.incomplete
                            }
                        } catch {
                            try Task.checkCancellation()
                            incomplete = true
                        }
                    }
                } else { incomplete = true }
            } else { incomplete = true }
        }
        return Self(format: kind, groups: groups, incomplete: incomplete, ociFiles: files)
    }

    static func privacyRows(_ data: Data, path: String) throws -> [String] {
        let report = try privacy(data)
        return [path] + report.groups.flatMap { group in
            group.rows.map { group.key + " " + $0 }
        }
    }

    static func privacy(_ data: Data) throws -> Self {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let keys = ["NSPrivacyTracking", "NSPrivacyTrackingDomains", "NSPrivacyCollectedDataTypes", "NSPrivacyAccessedAPITypes"]
        var groups = [Group]()
        for key in keys {
            guard let value = plist[key] else { continue }
            let values = (value as? [Any]) ?? [value]
            let rows = try values.enumerated().map { i, item in
                let json = try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .fragmentsAllowed])
                return "[\(i)] " + String(decoding: json, as: UTF8.self)
            }
            groups.append(Group(key: key, rows: rows))
        }
        guard !groups.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return Self(format: "PrivacyInfo.xcprivacy", groups: groups, incomplete: false)
    }

    private struct Crash: Decodable {
        struct Image: Decodable { let name: String?; let arch: String?; let uuid: String?; let base: UInt64?; let size: UInt64? }
        struct Frame: Decodable { let imageIndex: Int?; let imageOffset: UInt64?; let symbol: String?; let symbolLocation: UInt64? }
        struct Thread: Decodable { let triggered: Bool?; let frames: [Frame]? }
        let faultingThread: Int?
        let threads: [Thread]
        let usedImages: [Image]?
    }

    static func crashCategory(type: String?, signal: String?, termination: String?) -> String {
        switch type {
        case "EXC_BAD_ACCESS": return "memoryAccess"
        case "EXC_BAD_INSTRUCTION": return "illegalInstruction"
        case "EXC_ARITHMETIC": return "arithmetic"
        case "EXC_BREAKPOINT": return "breakpoint"
        case "EXC_RESOURCE": return "resourceLimit"
        case "EXC_GUARD": return "guardViolation"
        default: break
        }
        if termination == "DYLD" { return "dynamicLoader" }
        if termination == "CODESIGNING" { return "codeSigning" }
        switch signal {
        case "SIGABRT": return "abort"
        case "SIGSEGV", "SIGBUS": return "memoryAccess"
        case "SIGILL": return "illegalInstruction"
        case "SIGFPE": return "arithmetic"
        case "SIGKILL": return "killed"
        default: return "unknown"
        }
    }

    private static func crash(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        var body = data
        var metadata = [String: Any]()
        if let split = data.firstIndex(of: 10),
           let header = try? JSONSerialization.jsonObject(with: data[..<split]) as? [String: Any],
           !header.keys.contains("threads") {
            guard header["bug_type"] as? String == "309" else { throw CocoaError(.fileReadUnsupportedScheme) }
            metadata = header
            body = Data(data[(split + 1)...])
        }
        let report = try decoder.decode(Crash.self, from: body)
        guard let raw = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let type = raw["bug_type"], type as? String != "309" { throw CocoaError(.fileReadUnsupportedScheme) }
        let threadData = raw["threads"] as? [[String: Any]] ?? []
        let termination = raw["termination"] as? [String: Any] ?? [:]
        func fields(_ dict: [String: Any], _ keys: [String]) -> [String] {
            keys.compactMap { key in
                guard let value = dict[key], value is String || value is NSNumber else { return nil }
                return "\(key) = \(value)"
            }
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let images = report.usedImages ?? []
        var summary = ["SHA256 = " + hash, "bytes = \(data.count)"]
        summary += fields(metadata, ["bug_type", "app_name", "build_version", "platform", "timestamp"])
        summary += fields(raw, ["procName", "captureTime", "pid", "parentProc", "parentPid", "faultingThread"])
        summary += fields(raw["exception"] as? [String: Any] ?? [:], ["type", "signal", "subtype", "codes"])
        summary += fields(termination, ["namespace", "code", "indicator", "byProc", "byPid", "flags"])
        let exception = raw["exception"] as? [String: Any]
        summary.append("inferredCategory = " + crashCategory(type: exception?["type"] as? String,
            signal: exception?["signal"] as? String, termination: termination["namespace"] as? String))
        let imageRows = images.prefix(1024).enumerated().map { index, image in
            let base = image.base.map { "base=0x" + String($0, radix: 16) }
            let size = image.size.map { "size=\($0)" }
            return "[\(index)] " + [image.name, image.arch, image.uuid, base, size].compactMap { $0 }.joined(separator: " · ")
        }
        var groups = [Group(key: "IPS", rows: summary), Group(key: "usedImages", rows: imageRows)]
        let totalFrames = report.threads.reduce(0) { $0 + ($1.frames?.count ?? 0) }
        var unresolvedImages = 0, missingSymbols = 0, overflowCount = 0, outsideImage = 0
        var remaining = 2048
        var incomplete = images.count > 1024 || report.threads.count > 256
        for (index, thread) in report.threads.prefix(256).enumerated() {
            let frames = thread.frames ?? []
            let rows = frames.prefix(remaining).enumerated().map { i, frame in
                if frame.symbol?.isEmpty != false { missingSymbols += 1 }
                if let n = frame.imageIndex, images.indices.contains(n) {
                    if let size = images[n].size, let offset = frame.imageOffset, offset >= size {
                        outsideImage += 1
                    }
                } else { unresolvedImages += 1 }
                let image = frame.imageIndex.map { "[\($0)]" } ?? "[?]"
                let offset = frame.imageOffset.map { " + 0x" + String($0, radix: 16) } ?? ""
                var text = "#\(i)  \(image) \(frame.symbol ?? "?")\(offset)"
                if let location = frame.symbolLocation { text += " · symbol+\(location)" }
                if let n = frame.imageIndex, images.indices.contains(n), let base = images[n].base,
                   let displacement = frame.imageOffset {
                    let (address, overflow) = base.addingReportingOverflow(displacement)
                    if overflow { overflowCount += 1 } else { text += " · 0x" + String(address, radix: 16) }
                }
                return text
            }
            if threadData.indices.contains(index), let state = threadData[index]["threadState"] as? [String: Any] {
                var registers = [String]()
                func register(_ key: String, _ item: Any) {
                    let scalar = (item as? [String: Any])?["value"] ?? item
                    guard let number = scalar as? NSNumber, let n = UInt64(number.stringValue) else { return }
                    registers.append("\(key) = \(n) · 0x" + String(n, radix: 16))
                }
                for (key, value) in state.sorted(by: { $0.key < $1.key }) {
                    if key == "rosetta", let nested = value as? [String: Any] {
                        for (name, entry) in nested.sorted(by: { $0.key < $1.key }) { register("rosetta." + name, entry) }
                    } else if let array = value as? [Any] {
                        for (i, entry) in array.enumerated() { register("\(key)\(i)", entry) }
                    } else { register(key, value) }
                }
                if !registers.isEmpty {
                    if registers.count > 128 { incomplete = true }
                    groups.append(Group(key: "threads[\(index)].threadState", rows: Array(registers.prefix(128))))
                }
            }
            remaining -= rows.count
            incomplete = incomplete || frames.count > rows.count
            let triggered = thread.triggered == true || index == report.faultingThread
            groups.append(Group(key: "threads[\(index)]" + (triggered ? " · triggered" : ""), rows: rows))
        }
        var coverage = [
            "threads = \(min(256, report.threads.count))/\(report.threads.count)",
            "frames = \(2048 - remaining)/\(totalFrames)",
            "images = \(imageRows.count)/\(images.count)",
            "shownFrames.missingSymbol = \(missingSymbols)",
            "shownFrames.unresolvedImage = \(unresolvedImages)",
            "shownFrames.outsideImage = \(outsideImage)",
            "shownFrames.addressOverflow = \(overflowCount)"
        ]
        if let index = report.faultingThread, !report.threads.indices.contains(index) {
            coverage.append("invalidFaultingThread = \(index)")
        }
        groups.insert(Group(key: "coverage", rows: coverage), at: 2)
        return Self(format: "Apple IPS", groups: groups, incomplete: incomplete)
    }
}

struct InspectArtifactTool: Tool {
    let spec = ToolSpec(name: "app_artifact", description: "Statically inspect local PyTorch or pickle declarations without executing them, or inventory MetaTrader EX4 and EX5 properties, LabVIEW RSRC blocks, PyInstaller CArchive entries, deno compile payload markers and metadata key names in .exe/.x86_64/.arm64 hosts, Delphi MAP symbols and lines, IL2CPP global-metadata.dat, NSO and NRO segments, Image4 containers, Amiga Hunk segments, Windows shortcuts and Prefetch metadata, Protobuf descriptor sets, Java runtime images, .NET resource indexes, Classic Mac PEF sections, Lua 5.1–5.4 chunk headers, Windows EVTX record headers, VCD signal changes, Kubernetes audit JSON lines without identities or request bodies, saved PCAP and PCAPNG packet metadata without payloads, SQLite database headers, Linux ext2–4 and EROFS superblocks, romfs, PS-X EXE, Ogg Opus, XMA2, Bink 2 and Vulkan pipeline caches, read PNG/GIF/JPEG/WAV/FLAC media headers, Game Boy, GBA, DS, Nintendo 64 and Mega Drive (.gen) cartridge headers, Flash SWF headers and tags, a Qt RCC or Godot PCK archive (standalone or embedded in .exe/.x86_64/.arm64), Minecraft .mca/.mcr region inventory, local GGUF or safetensors model or .safetensors.index.json shard map, DDS, GLB, KTX, KTX2, Erlang BEAM module, Ren'Py RPA-2.0/3.0 archive index (names and ranges, data-only pickle), WPF BAML (.baml, or .baml streams in .resources and .g.resources inside .NET assemblies: assemblies, types, attributes, string table and xmlns names; values and text not shown), EVM bytecode (.evm hex or binary: disassembly, PUSH4 selectors, Solidity metadata), ELF layout, notes, declared dependencies, symbol versions, kernel module info, GPU code objects (.hsaco, .cubin: target, modes, kernel names), Linux core dumps (core, core.<pid>, *.core: threads with signals and registers, process info, fault address, mapped files; memory not read), EventPipe .nettrace v4/v5 (event counts by provider and event, lost events; payloads not decoded), UEFI firmware (.rom, .fd, .fv: flash regions, volumes, FFS files and sections, PE32/TE ranges, variable and NVAR names without values; LZMA, Brotli, EFI and Tiano sections unpacked), WebAssembly .wasm modules (pseudocode for the supported subset, otherwise sections with import and export names), IPA signed entitlements and CarPlay scenes and entitlements, toolchains (Go build info, .comment, Rust markers), DWARF compile units, C++ classes with defined vtables or typeinfo, UniFFI scaffolding exports and hardening indicators, PE/COFF headers, sections, imports, certificate table, hardening flags and .NET assembly identity with manifest resources for .exe, .dll and .sys (.so, .elf, .ko, .o), OCI image layout directory, HarmonyOS App Pack, HAP, HSP, IPA or APK inventory, APK signature status, Apple IPS crash, provisioning profile, privacy manifest or archive listing without extracting files. Reports may contain private diagnostic data.",
                        inputSchema: schema([("path", "string", "Local file or OCI image layout directory path")], required: ["path"]), risk: .external)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let url = resolvePath(try arguments.string("path"))
        let data: Data
        if ["ipa", "apk"].contains(url.pathExtension.lowercased()) {
            data = try JSONEncoder().encode(try await MobilePackage.inspect(url))
        } else {
            data = try JSONEncoder().encode(try await ArtifactInspection.inspect(url))
        }
        guard data.count <= 100_000 else { throw ToolFailure("Report too large for chat. Open it in Application Inspector.") }
        return ToolResult(String(decoding: data, as: UTF8.self))
    }
}
