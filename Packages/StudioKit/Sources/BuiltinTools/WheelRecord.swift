import CryptoKit
import Foundation

/// Compare only with declarations inside this wheel. No external index or signer is consulted.
enum WheelRecord {
    struct Entry {
        let path: String
        let hash: String
        let size: UInt64?
    }

    static func parse(_ text: String) throws -> [Entry] {
        let invalid = CocoaError(.fileReadCorruptFile)
        var entries = [Entry](), fields = [String](), value = ""
        var quoted = false, closed = false
        func finish() throws {
            fields.append(value)
            guard fields.count == 3, !fields[0].isEmpty, fields[0].utf8.count <= 4096,
                  !fields[0].contains("\0"), entries.count < 5000 else { throw invalid }
            let size = UInt64(fields[2])
            guard fields[2].isEmpty || (size != nil && fields[2].utf8.allSatisfy({ (48...57).contains($0) })) else {
                throw invalid
            }
            entries.append(Entry(path: fields[0], hash: fields[1], size: size))
            fields.removeAll(keepingCapacity: true)
            value = ""
            closed = false
        }
        // CSV delimiters can share a grapheme cluster with the next field.
        var afterCR = false
        for c in text.unicodeScalars {
            if afterCR {
                afterCR = false
                if c == "\n" { continue }
            }
            if quoted {
                if c == "\"" { quoted = false; closed = true } else { value.unicodeScalars.append(c) }
            } else if c == "\"" {
                if closed { value.unicodeScalars.append(c) } else if !value.isEmpty { throw invalid }
                quoted = true
                closed = false
            } else if c == "," {
                guard fields.count < 2 else { throw invalid }
                fields.append(value)
                value = ""
                closed = false
            } else if c == "\n" || c == "\r" {
                afterCR = c == "\r"
                try finish()
            } else {
                guard !closed else { throw invalid }
                value.unicodeScalars.append(c)
            }
        }
        guard !quoted else { throw invalid }
        if !fields.isEmpty || !value.isEmpty || closed { try finish() }
        guard !entries.isEmpty else { throw invalid }
        return entries
    }

    static func inspect(_ url: URL, path: String, members: [Substring], entries: [ZIPInventory.Entry]) async throws
        -> (rows: [String], incomplete: Bool) {
        let index = Dictionary(grouping: members.indices, by: { String(members[$0]) })
        guard let positions = index[path], positions.count == 1, let position = positions.first,
              entries[position].matches(path) else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = try await entries[position].read(from: url, timeout: .seconds(5))
        guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let records = try parse(text)
        var seen = Set<String>(), rows = [String](), incomplete = false
        var reads = 0, budget = 2_000_000
        let deadline = ContinuousClock.now + .seconds(10)
        func status(_ item: Entry) async throws -> String {
            guard seen.insert(item.path).inserted else { return "duplicateRow" }
            guard let found = index[item.path] else { return "missingMember" }
            guard found.count == 1, let i = found.first,
                  entries[i].matches(item.path)
            else { return "ambiguousMember" }
            if item.path == path && item.hash.isEmpty && item.size == nil { return "self" }
            guard let split = item.hash.firstIndex(of: "=") else { return "noDigest" }
            let algorithm = item.hash[..<split]
            guard ["sha256", "sha384", "sha512"].contains(String(algorithm)) else { return "unsupportedDigest" }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard reads < 8 && remaining > .zero else { return "limit" }
            reads += 1
            let data: Data
            do {
                data = try await entries[i].read(from: url, timeout: min(remaining, .seconds(5)))
            } catch {
                try Task.checkCancellation()
                return "unreadable"
            }
            if let size = item.size, size != data.count { return "sizeMismatch" }
            let digest: Data
            switch algorithm {
            case "sha384": digest = Data(SHA384.hash(data: data))
            case "sha512": digest = Data(SHA512.hash(data: data))
            default: digest = Data(SHA256.hash(data: data))
            }
            let encoded = digest.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return encoded == item.hash[item.hash.index(after: split)...] ? "matched" : "digestMismatch"
        }
        for item in records {
            try Task.checkCancellation()
            let result = try await status(item)
            if result != "matched" && result != "self" { incomplete = true }
            let row = result + " " + item.path.debugDescription
            budget -= row.utf8.count
            guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
            rows.append(row)
        }
        let missing = members.filter { !$0.hasSuffix("/") && !seen.contains(String($0)) }.count
        if missing > 0 { incomplete = true }
        rows.insert("membersWithoutRow = \(missing)", at: 0)
        return (rows, incomplete)
    }
}
