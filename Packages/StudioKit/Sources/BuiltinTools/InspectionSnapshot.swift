import Foundation

/// A saved inspection has no authority to open paths or reconnect to running processes.
public struct InspectionSnapshot: Decodable, Sendable {
    public let id: UUID
    public let date: Date
    public let name: String
    public let artifact: ArtifactInspection?
    public let mobile: MobilePackage?
    public let binary: AppInspection?
    public let bundle: AppBundleReport?
    public let usage: AppRuntime?
    public let windows: [AppWindowSnapshot]?
    public let decodedManifest: String?
    public let elf: String?
    public let wasm: String?
    public let machO: AppMachO?
    public let functions: [String: String]?

    public struct Session: Decodable, Sendable {
        public let version: Int
        public let records: [InspectionSnapshot]
        public let selected: UUID?
    }

    public static func readSession(_ url: URL) throws -> Session {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let session = try decoder.decode(Session.self, from: readData(url))
        let ids = Set(session.records.map(\.id))
        guard session.version == 1, (1...20).contains(session.records.count),
              ids.count == session.records.count, session.selected.map(ids.contains) ?? true,
              session.records.allSatisfy({ $0.isValid }) else { throw CocoaError(.fileReadCorruptFile) }
        return session
    }

    private var isValid: Bool {
        !name.isEmpty && (mobile != nil || binary != nil || usage != nil ||
            artifact != nil || elf != nil || wasm != nil)
    }

    public enum Imported: Sendable {
        case snapshot(InspectionSnapshot)
        case artifact(ArtifactInspection)
    }

    public static func openReport(_ url: URL) throws -> Imported {
        let data = try readData(url)
        if let snapshot = try? decode(data) { return .snapshot(snapshot) }
        if let artifact = try? JSONDecoder().decode(ArtifactInspection.self, from: data) {
            return .artifact(artifact)
        }
        return .artifact(try ArtifactInspection.reaResponse(data))
    }

    public static func read(_ url: URL) throws -> Self {
        try decode(readData(url))
    }

    private static func readData(_ url: URL) throws -> Data {
        let limit = 64 * 1024 * 1024
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        return data
    }

    private static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(Self.self, from: data)
        guard report.isValid else { throw CocoaError(.fileReadCorruptFile) }
        return report
    }
}

extension AppMachO {
    /// Compare exported text symbols by architecture and linkage name, ignoring relocation.
    public func functionChanges(from previous: Self) -> [String]? {
        guard !incomplete, !previous.incomplete else { return nil }
        func names(_ report: Self) -> Set<String> {
            Set(report.symbols.compactMap { symbol in
                symbol.functionName.map { symbol.architecture + "  " + $0 }
            })
        }
        let before = names(previous)
        let after = names(self)
        return after.subtracting(before).sorted().map { "+ " + $0 }
            + before.subtracting(after).sorted().map { "− " + $0 }
    }
}

extension AppMachO {
    /// Bound the worst-case cost of line matching on imported reports.
    public static func pseudocodeDifference(from before: String, to after: String) -> String {
        if before.utf8.elementsEqual(after.utf8) { return after }
        let old = before.split(separator: "\n", omittingEmptySubsequences: false)
        let new = after.split(separator: "\n", omittingEmptySubsequences: false)
        let count = min(old.count, new.count)
        var prefix = 0, suffix = 0
        while prefix < count, old[prefix].utf8.elementsEqual(new[prefix].utf8) { prefix += 1 }
        while suffix < count - prefix,
              old[old.count - suffix - 1].utf8.elementsEqual(new[new.count - suffix - 1].utf8) { suffix += 1 }
        let left = old[prefix..<(old.count - suffix)]
        let right = new[prefix..<(new.count - suffix)]
        guard left.count + right.count <= 512,
              before.utf8.count + after.utf8.count <= 131_072 else {
            let removed = left.map { "- " + $0 }
            let added = right.map { "+ " + $0 }
            return (["@@ \(prefix + 1) @@"] + removed + added).joined(separator: "\n")
        }

        // String equality normalizes Unicode. Match the bytes of saved lines instead.
        let changes = right.map { Data($0.utf8) }.difference(from: left.map { Data($0.utf8) })
        var removed = IndexSet(), added = IndexSet()
        for change in changes {
            switch change {
            case let .remove(offset, _, _): removed.insert(prefix + offset)
            case let .insert(offset, _, _): added.insert(prefix + offset)
            }
        }
        var i = prefix, j = prefix
        var output: [String] = []
        while i < left.endIndex || j < right.endIndex {
            if !removed.contains(i), !added.contains(j) {
                i += 1
                j += 1
                continue
            }
            output.append(i == j ? "@@ \(i + 1) @@" : "@@ -\(i + 1) +\(j + 1) @@")
            while removed.contains(i) {
                output.append("- " + left[i])
                i += 1
            }
            while added.contains(j) {
                output.append("+ " + right[j])
                j += 1
            }
        }
        return output.joined(separator: "\n")
    }
}
