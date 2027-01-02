import Foundation

/// Only allowlisted fields leave the audit log. Never copy request URIs, users,
/// object names, annotations, request bodies or server messages into a report.
enum AuditInventory {
    private struct Event: Decodable {
        struct Status: Decodable { let code: Int? }
        let apiVersion: String
        let kind: String
        let stage: String
        let verb: String
        let responseStatus: Status?
        let stageTimestamp: String?
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let limit = 8 * 1024 * 1024
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: limit), !data.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let truncated = UInt64(data.count) < size
        let decoder = JSONDecoder()
        let verbs: Set<String> = ["get", "list", "watch", "create", "update", "patch", "delete",
                                  "deletecollection", "connect", "proxy", "head", "options"]
        let stages: Set<String> = ["RequestReceived", "ResponseStarted", "ResponseComplete", "Panic"]
        var rows = [String]()
        var counts = [String: Int]()
        var rejected = 0
        var line = 0
        var start = data.startIndex
        while start < data.endIndex && rows.count < 5000 && line < 20000 {
            try Task.checkCancellation()
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            if end == data.endIndex && truncated { break }
            line += 1
            let bytes = data[start..<end]
            start = end == data.endIndex ? end : end + 1
            if bytes.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { continue }
            guard bytes.count <= 1024 * 1024,
                  let event = try? decoder.decode(Event.self, from: bytes),
                  event.apiVersion == "audit.k8s.io/v1", event.kind == "Event",
                  stages.contains(event.stage) else {
                rejected += 1
                continue
            }
            let verb = verbs.contains(event.verb) ? event.verb : "other"
            var row = "line=\(line) stage=\(event.stage) verb=\(verb)"
            if let code = event.responseStatus?.code, (100...599).contains(code) { row += " status=\(code)" }
            if let time = event.stageTimestamp, time.utf8.count <= 40,
               let date = (try? Date(time, strategy: .iso8601.time(includingFractionalSeconds: true)))
                ?? (try? Date(time, strategy: .iso8601)) {
                row += " epochSeconds=\(Int64(date.timeIntervalSince1970))"
            }
            counts[event.stage, default: 0] += 1
            rows.append(row)
        }
        guard !rows.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let facts = ["events = \(rows.count)", "skippedLines = \(rejected)", "bytesScanned = \(start)",
                     "scope = redacted audit stages"] + counts.keys.sorted().map { "\($0) = \(counts[$0, default: 0])" }
        return ArtifactInspection(format: "Kubernetes audit v1", groups: [
            .init(key: "header", rows: facts), .init(key: "events", rows: rows)
        ], incomplete: truncated || start < data.endIndex || rejected > 0)
    }
}
