import CryptoKit
import Foundation

enum BEAMInspection {
    private struct Reader {
        let data: Data
        var position = 0

        mutating func take(_ size: Int) throws -> Data {
            guard size >= 0, size <= data.count - position else { throw CocoaError(.fileReadCorruptFile) }
            defer { position += size }
            return data.subdata(in: position..<(position + size))
        }

        mutating func word() throws -> Int {
            try take(4).reduce(0) { ($0 << 8) | Int($1) }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func inspect(_ original: Data) async throws -> ArtifactInspection {
        var data = original
        var info = ["bytes=\(original.count) sha256=" + digest(original)]
        if original.starts(with: [31, 139]) {
            let result = try await ProcessRunner.run("/usr/bin/gzip", ["-dc"], timeout: .seconds(5),
                limit: 8_388_608, input: original, retainData: true)
            try Task.checkCancellation()
            guard result.status == 0, !result.timedOut, let decoded = result.completeData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = decoded
            info.append("gzip decodedBytes=\(data.count) sha256=" + digest(data))
        }
        var reader = Reader(data: data)
        guard try reader.take(4) == Data("FOR1".utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let end = try reader.word() + 8
        guard end >= 12, end <= data.count, try reader.take(4) == Data("BEAM".utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var partial = end != data.count
        info.append("formBytes=\(end) trailingBytes=\(data.count - end)")
        var chunks = [String](), tables = [String: Data]()
        while reader.position < end {
            try Task.checkCancellation()
            let offset = reader.position
            guard chunks.count < 5000, end - offset >= 8,
                  let name = String(data: try reader.take(4), encoding: .ascii) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let size = try reader.word()
            let padding = (4 - size % 4) % 4
            guard size + padding <= end - reader.position else { throw CocoaError(.fileReadCorruptFile) }
            let payload = try reader.take(size)
            let pad = try reader.take(padding)
            if let first = pad.firstIndex(where: { $0 != 0 }) {
                partial = true
                info.append("\(name) nonzeroPadding=\(pad.filter { $0 != 0 }.count) firstOffset=\(offset + 8 + size + first)")
            }
            chunks.append("\(name) offset=\(offset) bytes=\(8 + size + padding) payloadOffset=\(offset + 8) payloadBytes=\(size) sha256=" + digest(payload))
            tables[name] = payload
        }
        var groups = [ArtifactInspection.Group(key: "chunks", rows: chunks)]
        var atoms = [String]()
        let atomKey = tables["AtU8"] == nil ? "Atom" : "AtU8"
        for key in [atomKey, "ExpT", "ImpT", "FunT", "Code"] {
            guard let payload = tables[key] else { continue }
            var table = Reader(data: payload)
            var rows = [String]()
            do {
                let count = try table.word()
                if key == "Code" {
                    guard count >= 16, count <= payload.count - 4 else { throw CocoaError(.fileReadCorruptFile) }
                    for field in ["instructionSet", "highestOpcode", "labels", "functions"] {
                        rows.append(field + " = " + String(try table.word()))
                    }
                    rows.append("instructionBytes = \(payload.count - 4 - count)")
                } else {
                    guard count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
                    func atom(_ index: Int) throws -> String {
                        guard index > 0, index <= atoms.count else { throw CocoaError(.fileReadCorruptFile) }
                        return atoms[index - 1].debugDescription
                    }
                    for index in 0..<count {
                        if key == atomKey {
                            let length = Int(try table.take(1)[0])
                            let bytes = try table.take(length)
                            guard let name = String(data: bytes, encoding: key == "AtU8" ? .utf8 : .isoLatin1) else {
                                throw CocoaError(.fileReadCorruptFile)
                            }
                            atoms.append(name)
                            rows.append("\(index + 1) " + name.debugDescription)
                        } else {
                            let first = try atom(table.word())
                            if key == "ImpT" {
                                let function = try atom(table.word())
                                rows.append("\(first):\(function)/\(try table.word())")
                            } else {
                                var row = "\(first)/\(try table.word()) label=\(try table.word())"
                                if key == "FunT" {
                                    row += " index=\(try table.word()) free=\(try table.word()) uniq=\(try table.word())"
                                }
                                rows.append(row)
                            }
                        }
                    }
                    if table.position < payload.count {
                        partial = true
                        info.append("\(key) trailingBytes=\(payload.count - table.position)")
                    }
                }
            } catch {
                partial = true
                info.append("\(key) incomplete")
            }
            groups.append(.init(key: key, rows: rows))
        }
        groups.insert(.init(key: "form", rows: info), at: 0)
        return ArtifactInspection(format: "Erlang BEAM", groups: groups, incomplete: partial)
    }
}
