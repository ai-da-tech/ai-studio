import Foundation
import CryptoKit

/// Movie and DefineSprite timelines. Offsets refer to the uncompressed SWF.
enum SWFInspection {
    static var xzExecutable: String? {
        ["/opt/homebrew/bin/xz", "/usr/local/bin/xz", "/usr/bin/xz"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func inspect(_ file: FileHandle) async throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let limit = 64 * 1024 * 1024
        guard let header = try file.read(upToCount: 8), header.count == 8 else { throw invalid }
        let signature = String(decoding: header.prefix(3), as: UTF8.self)
        guard ["FWS", "CWS", "ZWS"].contains(signature), header[3] > 0 else { throw invalid }
        let length = header.suffix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
        guard length >= 16 else { throw invalid }
        var facts = ["signature = \(signature)", "version = \(header[3])", "uncompressedBytes = \(length)"]
        let body: Data
        if signature == "ZWS" {
            func partial(_ reason: String) -> ArtifactInspection {
                ArtifactInspection(format: "Flash SWF", groups: [.init(key: "header", rows: facts + [reason])], incomplete: true)
            }
            guard let properties = try file.read(upToCount: 9), properties.count == 9 else {
                return partial("truncatedLZMAHeader")
            }
            let compressed = properties.prefix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
            let dictionary = properties.suffix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
            let fileSize = try file.seekToEnd()
            guard fileSize >= 17 else { throw invalid }
            let actual = fileSize - 17
            facts += ["declaredCompressedBytes = \(compressed)", "storedCompressedBytes = \(actual)",
                      "lzmaProperties = \(properties[4])", "dictionaryBytes = \(dictionary)"]
            if actual != compressed { facts.append("compressedLengthMismatch") }
            guard properties[4] < 225 else { return partial("invalidLZMAProperties") }
            guard actual == compressed, compressed >= 5 else { return partial("invalidLZMAStream") }
            guard length <= limit, compressed <= limit, dictionary <= limit else { return partial("LZMALimitExceeded") }
            guard let executable = xzExecutable else { return partial("xzUnavailable") }
            try file.seek(toOffset: 17)
            guard let payload = try file.read(upToCount: compressed), payload.count == compressed else { throw invalid }
            // LZMA-Alone places the decoded size between the five properties bytes and the stream.
            var stream = Data(properties.suffix(5))
            withUnsafeBytes(of: UInt64(length - 8).littleEndian) { stream.append(contentsOf: $0) }
            stream.append(payload)
            let input = stream
            let result = try await ProcessRunner.$liveOutput.withValue(nil) {
                try await ProcessRunner.run(executable, ["-qqdc", "--format=lzma", "--memlimit-decompress=65MiB"],
                                            timeout: .seconds(15), limit: length - 8, input: input, retainData: true)
            }
            guard !result.timedOut, result.status == 0, let decoded = result.completeData,
                  decoded.count == length - 8 else { return partial("invalidLZMAStream") }
            body = decoded
        } else {
            guard length <= limit, let stored = try file.read(upToCount: limit - 7), stored.count <= limit - 8 else {
                throw CocoaError(.fileReadTooLarge)
            }
            body = signature == "CWS" ? try ArtifactZlib.decode(stored, size: length - 8) : stored
        }
        guard body.count == length - 8 else { throw invalid }

        let width = Int(body[0] >> 3)
        var bit = 5
        func coordinate() throws -> Int {
            guard width > 0, bit + width <= body.count * 8 else { throw invalid }
            var value = 0
            for _ in 0..<width {
                value = value * 2 + Int((body[bit / 8] >> (7 - bit % 8)) & 1)
                bit += 1
            }
            return value >= 1 << (width - 1) ? value - (1 << width) : value
        }
        let xMin = try coordinate(), xMax = try coordinate(), yMin = try coordinate(), yMax = try coordinate()
        guard xMax >= xMin, yMax >= yMin else { throw invalid }
        var cursor = (bit + 7) / 8
        func integer(_ count: Int, end: Int) throws -> Int {
            guard count <= end - cursor else { throw invalid }
            defer { cursor += count }
            return body[cursor..<(cursor + count)].reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        let rate = Double(try integer(2, end: body.count)) / 256, frames = try integer(2, end: body.count)
        facts += ["widthTwips = \(xMax - xMin)", "heightTwips = \(yMax - yMin)",
                  "frameRate = \(rate)", "declaredFrames = \(frames)"]
        let names = [0: "End", 1: "ShowFrame", 9: "SetBackgroundColor", 12: "DoAction", 39: "DefineSprite",
                     43: "FrameLabel", 56: "ExportAssets", 57: "ImportAssets", 59: "DoInitAction",
                     69: "FileAttributes", 71: "ImportAssets2", 76: "SymbolClass", 77: "Metadata", 72: "DoABCDefine", 82: "DoABC", 87: "DefineBinaryData"]
        var rows = [String](), partial = false
        var abcBudget = 500_000, abcTextBudget = 256 * 1024
        var nameBudget = 256 * 1024, remainingSymbols = 1000
        func readName(end: Int) -> String? {
            let stop = min(end, cursor + min(4096, nameBudget) + 1)
            guard let zero = body[cursor..<stop].firstIndex(of: 0),
                  let name = String(data: body[cursor..<zero], encoding: .utf8) else { return nil }
            nameBudget -= zero - cursor
            cursor = zero + 1
            return name.debugDescription
        }
        func timeline(end: Int, sprite: Int? = nil) throws -> (shown: Int, ended: Bool) {
            var shown = 0
            while cursor < end, rows.count < 5000 {
                try Task.checkCancellation()
                let offset = cursor + 8
                let record = try integer(2, end: end), code = record >> 6
                let bytes = record & 63 == 63 ? try integer(4, end: end) : record & 63
                guard bytes <= end - cursor, code > 1 || bytes == 0 else { throw invalid }
                let next = cursor + bytes
                let label = "\(names[code] ?? "Tag") code=\(code) uncompressedOffset=\(offset) bytes=\(bytes)"
                let index = rows.count
                rows.append(label + (sprite.map { " parentSprite=\($0)" } ?? ""))
                if code == 9 {
                    if bytes == 3 {
                        rows[index] += " rgb=#" + body[cursor..<next].map { String(format: "%02X", $0) }.joined()
                    } else { partial = true }
                } else if code == 43 || code == 77 {
                    if let name = readName(end: next) {
                        rows[index] += code == 43 ? " frame=\(shown + 1) label=\(name)" : " metadata=\(name)"
                        if code == 43, next - cursor == 1, body[cursor] == 1 {
                            rows[index] += " namedAnchor=true"
                            cursor += 1
                        }
                        if cursor != next { partial = true }
                    } else { partial = true }
                } else if code == 69, bytes == 4 {
                    let flags = try integer(4, end: next)
                    rows[index] += " flags=\(flags) actionScript3=\(flags & 8 != 0) useNetwork=\(flags & 1 != 0)"
                    rows[index] += " hasMetadata=\(flags & 16 != 0)"
                } else if code == 87, bytes >= 6 {
                    let id = try integer(2, end: next)
                    let reserved = try integer(4, end: next)
                    if reserved != 0 { partial = true }
                    let digest = SHA256.hash(data: body[cursor..<next])
                    rows[index] += " characterID=\(id) payloadBytes=\(next - cursor) sha256="
                    rows[index] += digest.map { String(format: "%02x", $0) }.joined()
                } else if [56, 57, 71, 76].contains(code) {
                    if code == 57 || code == 71 {
                        guard let source = readName(end: next) else {
                            partial = true
                            cursor = next
                            continue
                        }
                        rows[index] += " source=\(source)"
                        if code == 71 {
                            guard next - cursor >= 2, try integer(2, end: next) == 1 else {
                                partial = true
                                cursor = next
                                continue
                            }
                        }
                    }
                    guard next - cursor >= 2 else {
                        partial = true
                        cursor = next
                        continue
                    }
                    let count = try integer(2, end: next)
                    rows[index] += " symbols=\(count)"
                    for _ in 0..<count {
                        guard remainingSymbols > 0, next - cursor >= 3 else { partial = true; break }
                        let id = try integer(2, end: next)
                        guard let name = readName(end: next) else { partial = true; break }
                        rows[index] += " id=\(id) " + (code == 76 ? "class=" : "asset=") + name
                        remainingSymbols -= 1
                    }
                    if cursor != next { partial = true }
                } else if code == 72 || (code == 82 && bytes >= 5) {
                    if code == 82 {
                        let flags = try integer(4, end: next)
                        guard let name = readName(end: next) else {
                            partial = true
                            cursor = next
                            continue
                        }
                        rows[index] += " flags=\(flags) abcName=\(name)"
                    }
                    rows[index] += " abcBytes=\(next - cursor)"
                    var abc = SWFABC(body[cursor..<next], budget: abcBudget)
                    rows[index] += abc.summary(budget: &abcBudget, textBudget: &abcTextBudget)
                } else if code == 39, sprite == nil {
                    let id = try integer(2, end: next), declared = try integer(2, end: next)
                    let child = try timeline(end: next, sprite: id)
                    rows[index] += " spriteID=\(id) declaredFrames=\(declared) observedFrames=\(child.shown) endTag=\(child.ended)"
                    if !child.ended || cursor != next || child.shown != declared { partial = true }
                } else if code == 39 {
                    // A sprite timeline may reference another sprite but cannot define one.
                    partial = true
                }
                cursor = next
                if code == 1 { shown += 1 }
                if code == 0 { return (shown, true) }
            }
            return (shown, false)
        }
        let (shown, ended) = try timeline(end: body.count)
        facts += ["observedFrames = \(shown)", "endTag = \(ended)"]
        return ArtifactInspection(format: "Flash SWF", groups: [
            .init(key: "header", rows: facts), .init(key: "members", rows: rows)
        ], incomplete: partial || !ended || cursor != body.count || shown != frames)
    }
}
